import Foundation

public extension ServerCapabilities {
    /// True when the daemon advertises at least one capability added by the fork
    /// (ordinary `herdrdev/herdr` v0.9.5 advertises none of these).
    var indicatesFork: Bool {
        apiBridgeMulti
            || eventsV2
            || paneInputStream
            || gramUploadStream
            || agentTranscript
            || serverUpdate
            || paneHistory
            || agentAvatar
            || agentGroups
            || agentTopics
            || promptLog
            || paneHibernation
            || mcpGrants
    }
}

/// True when `error` is a definitive server refusal that `pane.stream` does not exist
/// (ordinary `herdrdev/herdr` v0.9.5 rejects `pane.stream` as an unknown method variant).
/// Transient transport errors, `pane_not_found`, and guest refusals return `false`.
public func isPaneStreamUnsupported(_ error: Error) -> Bool {
    guard let apiError = error as? APIError else { return false }
    let lowered = apiError.message.lowercased()
    return apiError.code == "invalid_request"
        && lowered.contains("unknown variant")
        && lowered.contains("pane.stream")
}

/// Remembers per host whether the machine's `herdr` lacks `api-bridge` and should be
/// addressed via `remote-api-bridge` directly. Hosts with `api-bridge` are never stored
/// here, so they incur no extra check or round trip. Once a host's `ping` advertises
/// fork capabilities after an update, the entry is cleared automatically.
public final class RemoteBridgeHostStore: @unchecked Sendable {
    public static let shared = RemoteBridgeHostStore(defaults: .standard)

    private static let storageKey = "herdrkit.remoteBridgeHosts.v1"

    private let lock = NSLock()
    private let defaults: UserDefaults?
    private var hosts: Set<String>

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let saved = defaults?.stringArray(forKey: Self.storageKey) {
            self.hosts = Set(saved.map(Self.normalize).filter { !$0.isEmpty })
        } else {
            self.hosts = []
        }
    }

    private static func normalize(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func usesRemoteBridge(host: String) -> Bool {
        let key = Self.normalize(host)
        guard !key.isEmpty else { return false }
        return lock.withLock { hosts.contains(key) }
    }

    public func markRemoteBridge(host: String) {
        let key = Self.normalize(host)
        guard !key.isEmpty else { return }
        lock.withLock {
            if hosts.insert(key).inserted {
                defaults?.set(Array(hosts).sorted(), forKey: Self.storageKey)
            }
        }
    }

    public func clearRemoteBridge(host: String) {
        let key = Self.normalize(host)
        guard !key.isEmpty else { return }
        lock.withLock {
            if hosts.remove(key) != nil {
                defaults?.set(Array(hosts).sorted(), forKey: Self.storageKey)
            }
        }
    }

    public func reset() {
        lock.withLock {
            hosts.removeAll()
            defaults?.removeObject(forKey: Self.storageKey)
        }
    }
}

/// Calm adaptive polling schedule for `pane.read` when the host does not support
/// `pane.stream` (ordinary `herdrdev/herdr`).
///
/// - When output changes, polls at `activeInterval` (1 s).
/// - When nothing changes, steps down calmly through `idleIntervals` (1.5 s -> 2.5 s -> 4 s).
/// - After user input, wakes up promptly after `inputGrace` (300 ms) so typing feels direct.
/// - On transient errors, backs off exponentially using `ReconnectBackoff`.
public struct PanePollSchedule: Sendable, Equatable {
    public var inputGrace: Duration
    public var activeInterval: Duration
    public var idleIntervals: [Duration]
    public private(set) var unchangedCount: Int = 0
    public private(set) var errorBackoff: ReconnectBackoff

    public init(
        inputGrace: Duration = .milliseconds(300),
        activeInterval: Duration = .milliseconds(1000),
        idleIntervals: [Duration] = [.milliseconds(1500), .milliseconds(2500), .milliseconds(4000)],
        errorBackoff: ReconnectBackoff = ReconnectBackoff(initial: .seconds(1), maximum: .seconds(15))
    ) {
        self.inputGrace = inputGrace
        self.activeInterval = activeInterval
        self.idleIntervals = idleIntervals
        self.errorBackoff = errorBackoff
    }

    public mutating func nextAfterRead(changed: Bool) -> Duration {
        errorBackoff.reset()
        if changed {
            unchangedCount = 0
            return activeInterval
        }
        guard !idleIntervals.isEmpty else { return activeInterval }
        let index = min(unchangedCount, idleIntervals.count - 1)
        unchangedCount += 1
        return idleIntervals[index]
    }

    public mutating func nextAfterError() -> Duration {
        errorBackoff.next()
    }

    public mutating func noteInput() -> Duration {
        unchangedCount = 0
        errorBackoff.reset()
        return inputGrace
    }

    public mutating func reset() {
        unchangedCount = 0
        errorBackoff.reset()
    }
}

/// Converts bare LF (`\n`) in `pane.read` snapshots to CRLF (`\r\n`) so a raw VT
/// emulator (`SwiftTerm`) starts every line at column 0 without staircasing.
public func normalizePaneReadForTerminal(_ text: String) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(text.utf8.count + 32)
    var prev: UInt8 = 0
    for byte in text.utf8 {
        if byte == 0x0A && prev != 0x0D {
            out.append(0x0D)
        }
        out.append(byte)
        prev = byte
    }
    return out
}
