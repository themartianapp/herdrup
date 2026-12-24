import Foundation

/// Sample count, median, 95th percentile and slowest value of one wait duration, in milliseconds.
public struct WaitTimeStats: Sendable, Equatable {
    public let count: Int
    public let median: Double
    public let p95: Double
    public let max: Double

    /// Nearest-rank percentiles over `values` (seconds), reported in milliseconds.
    /// nil when there is nothing to summarise.
    public init?(seconds values: [TimeInterval]) {
        guard let summary = DurationSummary(seconds: values, slowPercentile: 0.95) else { return nil }
        count = summary.count
        median = summary.median
        p95 = summary.slow
        max = summary.max
    }
}

/// Snapshot of real owner wait times measured on this device.
public struct WaitTimesReport: Sendable, Equatable {
    /// Send tapped -> server call that delivers the prompt returned success.
    public let sendAccepted: WaitTimeStats?
    /// Send tapped -> staged message matched with its entry in the agent's transcript.
    public let sendShown: WaitTimeStats?
    /// Chat became visible -> transcript loaded from disk cache.
    public let chatOpenCached: WaitTimeStats?
    /// Chat became visible -> transcript loaded from the server.
    public let chatOpenServer: WaitTimeStats?
    /// Sends that failed or were cancelled before the server accepted them.
    public let failedSends: Int
    /// Chats the owner left before their first rows loaded.
    public let leftBeforeLoad: Int

    public static let empty = WaitTimesReport(
        sendAccepted: nil, sendShown: nil,
        chatOpenCached: nil, chatOpenServer: nil,
        failedSends: 0, leftBeforeLoad: 0)

    public var isEmpty: Bool {
        sendAccepted == nil && sendShown == nil
            && chatOpenCached == nil && chatOpenServer == nil
            && failedSends == 0 && leftBeforeLoad == 0
    }

    /// Plain-word summary lines shared by Settings and the copied report.
    public func plainLines() -> [String] {
        [
            Self.line("Send accepted", sendAccepted),
            Self.line("Send shown", sendShown),
            Self.line("Chat open, cached", chatOpenCached),
            Self.line("Chat open, server", chatOpenServer),
            "\(failedSends) send\(failedSends == 1 ? "" : "s") failed, "
                + "\(leftBeforeLoad) chat\(leftBeforeLoad == 1 ? "" : "s") left before loading",
        ]
    }

    private static func line(_ label: String, _ stats: WaitTimeStats?) -> String {
        guard let stats else { return "\(label): no data" }
        return DurationSummary.line(
            label, count: stats.count, median: stats.median, slow: stats.p95, max: stats.max,
            medianWord: "median", slowWord: "95%", maxWord: "slowest")
    }
}

/// Measures owner wait times on the device: send-to-accepted, send-to-shown, and chat-open
/// (cached vs server). Stores durations and counts only — no message text or agent names.
public final class WaitTimesRecorder: @unchecked Sendable {
    public static let shared = WaitTimesRecorder()

    /// Samples kept per wait category.
    public static let ringCapacity = 1000
    /// Upper bound on in-flight sends or opens tracked at once.
    static let maxPending = 256

    private struct PendingSend {
        let startedAt: TimeInterval
        let order: UInt64
        var accepted = false
        var shown = false
    }

    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var nextOrder: UInt64 = 0
    private var nextOpenToken: UInt64 = 0
    private var pendingSends: [String: PendingSend] = [:]
    private var pendingOpens: [UInt64: TimeInterval] = [:]
    private var sendAcceptedRing: SampleRing<TimeInterval>
    private var sendShownRing: SampleRing<TimeInterval>
    private var chatOpenCachedRing: SampleRing<TimeInterval>
    private var chatOpenServerRing: SampleRing<TimeInterval>
    private var failedSends = 0
    private var leftBeforeLoad = 0

    /// `clock` must be monotonic; tests inject a fake one.
    public init(
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        capacity: Int = WaitTimesRecorder.ringCapacity
    ) {
        self.clock = clock
        self.sendAcceptedRing = SampleRing(capacity: capacity)
        self.sendShownRing = SampleRing(capacity: capacity)
        self.chatOpenCachedRing = SampleRing(capacity: capacity)
        self.chatOpenServerRing = SampleRing(capacity: capacity)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: Send path

    /// Send was tapped and a staged outgoing message with opaque token `id` was created.
    public func sendStarted(id: String) {
        let now = clock()
        locked {
            if pendingSends.count >= Self.maxPending,
               let oldest = pendingSends.min(by: { $0.value.order < $1.value.order })?.key {
                pendingSends.removeValue(forKey: oldest)
            }
            nextOrder &+= 1
            pendingSends[id] = PendingSend(startedAt: now, order: nextOrder)
        }
    }

    /// The server call that delivers the prompt returned success.
    public func sendAccepted(id: String) {
        let now = clock()
        locked {
            guard var entry = pendingSends[id], !entry.accepted else { return }
            sendAcceptedRing.append(max(0, now - entry.startedAt))
            entry.accepted = true
            if entry.shown {
                pendingSends.removeValue(forKey: id)
            } else {
                pendingSends[id] = entry
            }
        }
    }

    /// The staged message was matched with its entry in the agent's transcript.
    public func sendShown(id: String) {
        let now = clock()
        locked {
            guard var entry = pendingSends[id], !entry.shown else { return }
            sendShownRing.append(max(0, now - entry.startedAt))
            entry.shown = true
            if entry.accepted {
                pendingSends.removeValue(forKey: id)
            } else {
                pendingSends[id] = entry
            }
        }
    }

    /// The send failed or was cancelled before the server accepted it.
    public func sendFailed(id: String) {
        locked {
            guard let entry = pendingSends.removeValue(forKey: id) else { return }
            if !entry.accepted && !entry.shown {
                failedSends += 1
            }
        }
    }

    // MARK: Chat open path

    /// A chat became visible. Returns an opaque token for `chatOpenLoaded`, `chatOpenLeft`,
    /// or `chatOpenCancelled`.
    public func chatOpenStarted() -> UInt64 {
        let now = clock()
        return locked {
            if pendingOpens.count >= Self.maxPending,
               let oldest = pendingOpens.keys.min() {
                pendingOpens.removeValue(forKey: oldest)
            }
            nextOpenToken &+= 1
            let token = nextOpenToken
            pendingOpens[token] = now
            return token
        }
    }

    /// The chat's transcript loaded (`cached: true` if from disk cache, `false` if from server).
    public func chatOpenLoaded(_ token: UInt64, cached: Bool) {
        let now = clock()
        locked {
            guard let startedAt = pendingOpens.removeValue(forKey: token) else { return }
            let elapsed = max(0, now - startedAt)
            if cached {
                chatOpenCachedRing.append(elapsed)
            } else {
                chatOpenServerRing.append(elapsed)
            }
        }
    }

    /// The owner left the chat before its transcript loaded.
    public func chatOpenLeft(_ token: UInt64) {
        locked {
            guard pendingOpens.removeValue(forKey: token) != nil else { return }
            leftBeforeLoad += 1
        }
    }

    /// The app closed the chat before it could load (for example `transcript_unsupported`):
    /// drops the pending open without counting it as left before loading.
    public func chatOpenCancelled(_ token: UInt64) {
        locked {
            _ = pendingOpens.removeValue(forKey: token)
        }
    }

    // MARK: Reports

    public func report() -> WaitTimesReport {
        locked {
            WaitTimesReport(
                sendAccepted: WaitTimeStats(seconds: sendAcceptedRing.samples),
                sendShown: WaitTimeStats(seconds: sendShownRing.samples),
                chatOpenCached: WaitTimeStats(seconds: chatOpenCachedRing.samples),
                chatOpenServer: WaitTimeStats(seconds: chatOpenServerRing.samples),
                failedSends: failedSends,
                leftBeforeLoad: leftBeforeLoad)
        }
    }

    /// Plain-text block appended to the copied latency report.
    public func reportText() -> String {
        let snapshot = report()
        var lines = ["Waiting"]
        if snapshot.isEmpty {
            lines.append("  No waits measured yet.")
        } else {
            lines.append(contentsOf: snapshot.plainLines().map { "  " + $0 })
        }
        return lines.joined(separator: "\n")
    }

    /// Forget every sample, count, and in-flight operation.
    public func reset() {
        locked {
            pendingSends.removeAll()
            pendingOpens.removeAll()
            sendAcceptedRing.removeAll()
            sendShownRing.removeAll()
            chatOpenCachedRing.removeAll()
            chatOpenServerRing.removeAll()
            failedSends = 0
            leftBeforeLoad = 0
        }
    }
}

/// One chat view's open wait: decides when a measurement starts, finishes, is abandoned or
/// is dropped, and reports it to the recorder.
public struct ChatOpenWaitTracker: Sendable {
    private let recorder: WaitTimesRecorder
    private var isVisible = false
    private var token: UInt64?

    public init(recorder: WaitTimesRecorder) {
        self.recorder = recorder
    }

    /// The chat appeared. `loaded`: its transcript is already in memory, so nobody waits.
    public mutating func noteVisible(loaded: Bool) {
        guard !isVisible else { return }
        isVisible = true
        if !loaded { token = recorder.chatOpenStarted() }
    }

    /// The chat disappeared or became inactive.
    public mutating func noteLeft() {
        isVisible = false
        guard let token else { return }
        self.token = nil
        recorder.chatOpenLeft(token)
    }

    /// The store changed. `loaded`: a transcript from the server or the disk cache is there
    /// (staged messages alone are not one). `unsupported`: the app itself closes the chat, so
    /// the open is dropped without counting it as left.
    public mutating func update(loaded: Bool, cached: Bool, unsupported: Bool) {
        guard let token, loaded || unsupported else { return }
        self.token = nil
        if unsupported {
            recorder.chatOpenCancelled(token)
        } else {
            recorder.chatOpenLoaded(token, cached: cached)
        }
    }
}
