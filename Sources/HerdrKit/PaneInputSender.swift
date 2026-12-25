import Foundation

/// The terminal's key-input path for one pane: every byte typed goes out in order,
/// over the pane's `pane.input.stream` when it has one, else `pane.send_text`.
///
/// `pane.send_text` is drained stop-and-wait: one request in flight, everything typed
/// meanwhile coalesced into the next, so each burst waits a full round trip before it
/// can leave. The stream writes every `enqueue` as a frame at once and acks arrive
/// later. It opens in the background on the first key; until it is open, and whenever
/// it cannot be had (a federated pane, a non-SSH transport, an older daemon, a failed
/// open), keys keep the `send_text` drain. A failed open or a failed stream is not
/// retried for `reopenAfter`.
///
/// ORDER across the two paths and server-side key RPCs (`agent.send_keys`) is kept by a
/// single FIFO queue and never letting conflicting routes run at once:
/// - `send_text` → stream: frames are written only while no `send_text` is in flight.
///   A stream that opens mid-send waits for that send to return; what was typed
///   meanwhile then goes out as the first frame.
/// - stream → `send_text`: the drain runs only while there is no stream. A stream that
///   fails or is closed stays the route (keys typed meanwhile wait in `queue`) until
///   its `.ended` event arrives, which comes after its last ack and only once the
///   channel can no longer deliver a frame: every frame is then resolved, acked or
///   counted lost, before the first `send_text` goes.
/// - barriers (`enqueueBarrier`, e.g. `agent.send_keys` for Escape/arrows on a named
///   agent): a barrier waits until every earlier byte (`send_text` or stream frame) is
///   acknowledged or resolved, and holds all bytes/barriers enqueued after it until the
///   barrier returns (success, error, or timeout).
///
/// TAPS (`enqueueForAck`, `enqueueBarrier`: the key row) follow two more rules typed text
/// (`enqueue`) does not:
/// - A tap that fails cancels the taps already queued behind it rather than silently
///   changing a chord: a failed Down never lets the Enter tapped after it confirm another
///   menu item. Their receipts fail with `.cancelled`; typed text stays queued, and
///   anything enqueued after the failure goes out as usual.
/// - `stop` hands the taps at the head of the queue over instead of dropping them: they
///   still go out in order, once what is in flight has resolved. The first typed batch
///   still queued, and everything behind it, is dropped, so the pane never gets a key
///   with a gap before it.
///
/// Frames never acked are counted lost, NOT resent: they may already have reached the
/// PTY, and typing an Enter twice is worse than losing a key the user can see is
/// missing.
@MainActor
public final class PaneInputSender {
    public typealias SendText = @Sendable (_ text: String) async throws -> Void
    public typealias OpenStream = @Sendable () async -> PaneInputChannel?
    public typealias BarrierOperation = @MainActor () async throws -> Void

    public enum DeliveryError: Error, Equatable, Sendable {
        /// The input sender stopped before the batch was acknowledged.
        case stopped
        /// A tap queued before this one failed, so this one was never sent.
        case cancelled
        /// The send failed or the stream ended without acknowledging this batch;
        /// whether the bytes reached the PTY is unknown.
        case deliveryUncertain
    }

    public enum DeliveryOutcome: Sendable {
        case delivered
        case stopped
        case cancelled
        case failed(Error, cancelledLaterKeys: Bool)
    }

    /// Awaitable delivery handle returned synchronously by `enqueueForAck(_:)` and
    /// `enqueueBarrier(_:)`. Safe to await even if the batch resolved before the
    /// caller's task began awaiting.
    @MainActor
    public struct DeliveryReceipt {
        private let slot: AckSlot?
        private let immediate: Result<Void, Error>?
        private let multi: [DeliveryReceipt]?

        public static var succeeded: DeliveryReceipt {
            DeliveryReceipt(slot: nil, immediate: .success(()), multi: nil)
        }

        public static func failed(_ error: Error) -> DeliveryReceipt {
            DeliveryReceipt(slot: nil, immediate: .failure(error), multi: nil)
        }

        /// Combines multiple receipts into one that settles once every constituent receipt has.
        public static func all(_ receipts: [DeliveryReceipt]) -> DeliveryReceipt {
            let pending = receipts.filter { !$0.isResolved }
            if pending.isEmpty { return .succeeded }
            if pending.count == 1 { return pending[0] }
            return DeliveryReceipt(slot: nil, immediate: nil, multi: pending)
        }

        public var isResolved: Bool {
            if immediate != nil { return true }
            if let slot { return slot.isResolved }
            if let multi { return multi.allSatisfy(\.isResolved) }
            return true
        }

        fileprivate init(slot: AckSlot) {
            self.slot = slot
            self.immediate = nil
            self.multi = nil
        }

        private init(slot: AckSlot?, immediate: Result<Void, Error>?, multi: [DeliveryReceipt]?) {
            self.slot = slot
            self.immediate = immediate
            self.multi = multi
        }

        public func wait() async throws {
            if let immediate {
                return try immediate.get()
            }
            if let slot {
                try await slot.wait()
            }
            if let multi {
                for receipt in multi {
                    try await receipt.wait()
                }
            }
        }

        /// Awaits the delivery outcome, including whether a failure cancelled taps queued behind it.
        public func waitForOutcome() async -> DeliveryOutcome {
            let result: Result<Void, Error>
            let cancelledLaterKeys: Bool
            if let immediate {
                result = immediate
                cancelledLaterKeys = false
            } else if let slot {
                do {
                    try await slot.wait()
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
                cancelledLaterKeys = slot.cancelledLaterKeys
            } else {
                return .delivered
            }
            switch result {
            case .success:
                return .delivered
            case .failure(DeliveryError.stopped):
                return .stopped
            case .failure(DeliveryError.cancelled):
                return .cancelled
            case .failure(let error):
                return .failed(error, cancelledLaterKeys: cancelledLaterKeys)
            }
        }

        /// Returns once the batch resolved, however it went, or after `limit` seconds,
        /// whichever comes first.
        public func settle(within limit: TimeInterval) async {
            if let multi {
                let end = ProcessInfo.processInfo.systemUptime + max(0, limit)
                for receipt in multi where !receipt.isResolved {
                    let remaining = end - ProcessInfo.processInfo.systemUptime
                    guard remaining > 0 else { return }
                    await receipt.settle(within: remaining)
                }
                return
            }
            guard let slot, !slot.isResolved else { return }
            let gate = AckSlot()
            slot.followers.append(gate)
            let deadline = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(max(0, limit) * 1_000_000_000))
                gate.resolve(.success(()))
            }
            try? await gate.wait()
            deadline.cancel()
        }
    }

    @MainActor
    fileprivate final class AckSlot {
        let through: UInt64
        let tapSeq: UInt64
        private var result: Result<Void, Error>?
        private(set) var cancelledLaterKeys = false
        private var waiters: [CheckedContinuation<Void, Error>] = []
        /// Resolved with this slot (`DeliveryReceipt.settle`).
        var followers: [AckSlot] = []

        var isResolved: Bool { result != nil }

        init(through: UInt64 = 0, tapSeq: UInt64 = 0) {
            self.through = through
            self.tapSeq = tapSeq
        }

        func resolve(_ result: Result<Void, Error>, cancelledLaterKeys: Bool = false) {
            guard self.result == nil else { return }
            self.result = result
            self.cancelledLaterKeys = cancelledLaterKeys
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume(with: result)
            }
            let following = followers
            followers.removeAll()
            for follower in following {
                follower.resolve(result)
            }
        }

        func wait() async throws {
            if let result {
                return try result.get()
            }
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(continuation)
            }
        }
    }

    private struct Barrier {
        let operation: BarrierOperation
        let slot: AckSlot
    }

    private enum QueuedItem {
        /// `tap`: the receipt of a key-row tap (`enqueueForAck`), which is never coalesced;
        /// nil for typed text.
        case text(String, through: UInt64, tap: AckSlot?)
        case barrier(Barrier)

        var tapSlot: AckSlot? {
            switch self {
            case .text(_, _, let tap): return tap
            case .barrier(let barrier): return barrier.slot
            }
        }
    }

    /// Initial cooldown after a failed open or failed stream before reopening, with
    /// bounded exponential backoff up to `defaultMaxReopenAfter` on repeated failures.
    public nonisolated static let defaultReopenAfter: TimeInterval = 3
    public nonisolated static let defaultMaxReopenAfter: TimeInterval = 30
    /// How long a composer send waits for the taps queued before it (`queuedTaps()`):
    /// past the stream's 5 s ack deadline, so it never waits on a stream that is down.
    public nonisolated static let queuedTapsWaitLimit: TimeInterval = 10

    private let sendText: SendText
    private let openStream: OpenStream?
    private let recorder: TypingLatencyRecorder
    private let reopenAfter: TimeInterval
    private let maxReopenAfter: TimeInterval
    private let now: () -> TimeInterval

    /// Ordered FIFO of bytes and RPC barriers not yet dispatched.
    private var queue: [QueuedItem] = []
    /// The `send_text` drain; non-nil while a `send_text` may be in flight.
    private var textDrain: Task<Void, Never>?
    /// The barrier operation currently running (e.g. `agent.send_keys`). While non-nil,
    /// nothing behind it in `queue` may be dispatched.
    private var activeBarrier: Barrier?
    private var opening: Task<Void, Never>?
    /// Bumped by `closeStream`/`stop`: an open that resolves under an older value is
    /// closed instead of adopted.
    private var generation = 0
    private var stream: PaneInputChannel?
    /// Frames written and not yet acked, oldest first: the seq of each `enqueue`'s last
    /// frame, the recorder batch its keys went out in, and the last `enqueue` it carries.
    private var unacked: [(seq: UInt64, batch: UInt64, through: UInt64)] = []
    /// Number of the last `enqueue`.
    private var enqueued: UInt64 = 0
    private var nextOpenAt: TimeInterval = -.infinity
    private var consecutiveOpenFailures = 0
    private var reopenWhenEnded = false
    private var stopped = false
    private var ackSlots: [AckSlot] = []
    /// Monotonic tap sequence number for `queuedTaps()` drain tracking.
    private var tapSeq: UInt64 = 0
    /// Sequence numbers of taps still in flight or queued (not yet finished, dropped, or cancelled).
    /// Unlike UI receipts, in-flight taps stay here across `stop()` until their send/barrier finishes.
    private var liveTaps: Set<UInt64> = []
    /// Drain gates returned by `queuedTaps()`, resolved once no tap `<= through` remains in `liveTaps`.
    private var drainWaiters: [(through: UInt64, gate: AckSlot)] = []
    /// Set by `stop` while handed-over taps or work in flight remain, so they still
    /// resolve; cleared once the sender is idle.
    private var keepAlive: PaneInputSender?

    /// Called when the server has answered every `enqueue` numbered up to `through`
    /// (the number `enqueue` returned): a `send_text` returned, or the stream acked the
    /// frame carrying it. `failed`: the send failed, or the stream ended without acking
    /// it, so whether those keys reached the pane is unknown. Answers come in order.
    public var onAcked: ((_ through: UInt64, _ failed: Bool) -> Void)?

    /// - Parameters:
    ///   - sendText: one `pane.send_text` for the pane.
    ///   - openStream: opens the pane's input stream, nil when it cannot. Pass nil for
    ///     a pane that must never stream.
    public init(
        sendText: @escaping SendText,
        openStream: OpenStream?,
        recorder: TypingLatencyRecorder = .shared,
        reopenAfter: TimeInterval = PaneInputSender.defaultReopenAfter,
        maxReopenAfter: TimeInterval = PaneInputSender.defaultMaxReopenAfter,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.sendText = sendText
        self.openStream = openStream
        self.recorder = recorder
        self.reopenAfter = reopenAfter
        self.maxReopenAfter = max(reopenAfter, maxReopenAfter)
        self.now = now
    }

    /// Whether keys currently go out on the input stream.
    public var isStreaming: Bool { stream != nil }

    /// Sends `text` after everything enqueued before it. Returns its number, increasing
    /// per call, which `onAcked` reports; 0 when nothing is sent.
    @discardableResult
    public func enqueue(_ text: String) -> UInt64 {
        guard !stopped, !text.isEmpty else { return 0 }
        enqueued += 1
        if case .text(let existing, _, .none) = queue.last {
            queue[queue.count - 1] = .text(existing + text, through: enqueued, tap: nil)
        } else {
            queue.append(.text(text, through: enqueued, tap: nil))
        }
        pump()
        return enqueued
    }

    /// Synchronously enqueues a key-row tap's `text` onto the ordered input path and
    /// returns a receipt whose `wait()` awaits server acknowledgement (or throws
    /// `DeliveryError`). Used by control-bar plain/raw keycaps so tap order equals byte
    /// order with typing.
    public func enqueueForAck(_ text: String) -> DeliveryReceipt {
        guard !stopped else { return .failed(DeliveryError.stopped) }
        guard !text.isEmpty else { return .succeeded }
        enqueued += 1
        tapSeq += 1
        let slot = AckSlot(through: enqueued, tapSeq: tapSeq)
        liveTaps.insert(tapSeq)
        ackSlots.append(slot)
        queue.append(.text(text, through: enqueued, tap: slot))
        pump()
        return DeliveryReceipt(slot: slot)
    }

    /// Enqueues a tap's `text` onto the ordered input path and awaits server
    /// acknowledgement. Throws `DeliveryError.deliveryUncertain` if the send fails or the
    /// stream ends without acknowledging it, `.cancelled` if an earlier tap failed, or
    /// `.stopped` if the sender stops first.
    public func send(_ text: String) async throws {
        try await enqueueForAck(text).wait()
    }

    /// A drain receipt for every tap enqueued so far: it resolves only once every tap
    /// already in flight or handed over has actually finished (or been dropped/cancelled),
    /// separate from UI receipts that `stop()` fails with `.stopped`. A composer send
    /// settles it first so a prompt never overtakes an Escape tapped before it.
    public func queuedTaps() -> DeliveryReceipt {
        let target = tapSeq
        guard liveTaps.contains(where: { $0 <= target }) else { return .succeeded }
        let gate = AckSlot()
        drainWaiters.append((through: target, gate: gate))
        return DeliveryReceipt(slot: gate)
    }

    /// Synchronously enqueues an out-of-band key RPC (e.g. `agent.send_keys` for Escape
    /// or arrow keys on a named agent) as a two-way ordering barrier:
    /// - waits until all bytes enqueued before it are acknowledged (or resolved), and
    /// - holds all bytes/barriers enqueued after it until `operation` returns (whether it
    ///   succeeds, throws, or times out).
    public func enqueueBarrier(_ operation: @escaping BarrierOperation) -> DeliveryReceipt {
        guard !stopped else { return .failed(DeliveryError.stopped) }
        tapSeq += 1
        let slot = AckSlot(tapSeq: tapSeq)
        liveTaps.insert(tapSeq)
        queue.append(.barrier(Barrier(operation: operation, slot: slot)))
        pump()
        return DeliveryReceipt(slot: slot)
    }

    /// Eagerly opens `pane.input.stream` in the background before the first keystroke
    /// when no stream is open and cooldown allows.
    public func prepareStream() {
        guard !stopped, stream == nil else { return }
        openIfDue()
    }

    /// Resets any suspect/stale stream (e.g. on `pane.stream` reconnect, foreground
    /// return, or network path change), clears reopen backoff, and optionally opens a
    /// fresh stream immediately.
    public func resetStream(reopen: Bool = true) {
        guard !stopped else { return }
        generation += 1
        opening?.cancel()
        opening = nil
        consecutiveOpenFailures = 0
        nextOpenAt = -.infinity
        if let existing = stream {
            if unacked.isEmpty {
                // Nothing in flight: detach at once so the replacement opens immediately
                // rather than blocking behind the dead/closing channel.
                stream = nil
                reopenWhenEnded = false
                existing.close()
            } else {
                reopenWhenEnded = reopen
                existing.close()
            }
        } else {
            reopenWhenEnded = false
        }
        if reopen && stream == nil {
            openIfDue()
        }
    }

    /// The pane left the foreground: close its stream. If no frames are in flight, the
    /// channel is detached at once so a quick switch back opens a fresh stream with no
    /// stall; if frames are unacked, keys typed until it ends wait (at most `closeTimeout`)
    /// so they cannot overtake in-flight frames. The next key opens a new stream without
    /// waiting out `reopenAfter`.
    public func closeStream() {
        generation += 1
        opening?.cancel()
        opening = nil
        reopenWhenEnded = false
        guard let existing = stream else { return }
        if unacked.isEmpty {
            stream = nil
            existing.close()
        } else {
            existing.close()
        }
    }

    /// The pane stopped: nothing new is accepted, the stream is closed, and the receipts
    /// of what is in flight (`send_text`, barrier, frames) fail with `.stopped` at once.
    /// That work is not cut off: it may already be on its way. The taps at the head of
    /// the queue are handed over and still go out in order once it has resolved, each
    /// exactly once, their receipts resolving as they land; the first typed batch still
    /// queued and everything behind it are dropped, their receipts failing with
    /// `.stopped`. The sender keeps itself alive until the handed-over taps are out.
    public func stop() {
        guard !stopped else { return }
        stopped = true
        let handedOver = queue.firstIndex { $0.tapSlot == nil } ?? queue.count
        for item in queue[handedOver...] {
            guard let slot = item.tapSlot else { continue }
            ackSlots.removeAll { $0 === slot }
            slot.resolve(.failure(DeliveryError.stopped))
            liveTaps.remove(slot.tapSeq)
        }
        queue.removeSubrange(handedOver...)
        resolveDrainWaiters()
        // In-flight slots stay listed, resolved: a failed tap among them still cancels
        // the taps handed over behind it, and their `tapSeq` stays in `liveTaps` until
        // the in-flight send/barrier finishes.
        for slot in ackSlots where !queue.contains(where: { $0.tapSlot === slot }) {
            slot.resolve(.failure(DeliveryError.stopped))
        }
        activeBarrier?.slot.resolve(.failure(DeliveryError.stopped))
        closeStream()
        if !isIdle { keepAlive = self }
        pump()
    }

    private var isIdle: Bool {
        queue.isEmpty && textDrain == nil && activeBarrier == nil && unacked.isEmpty
    }

    private func finishTap(_ seq: UInt64) {
        guard liveTaps.remove(seq) != nil else { return }
        resolveDrainWaiters()
    }

    private func resolveDrainWaiters() {
        guard !drainWaiters.isEmpty else { return }
        var remaining: [(through: UInt64, gate: AckSlot)] = []
        remaining.reserveCapacity(drainWaiters.count)
        for waiter in drainWaiters {
            if liveTaps.contains(where: { $0 <= waiter.through }) {
                remaining.append(waiter)
            } else {
                waiter.gate.resolve(.success(()))
            }
        }
        drainWaiters = remaining
    }

    /// A tap failed: fails every tap still queued with `.cancelled`, rather than silently
    /// changing a chord. Typed text stays queued. Returns whether any queued tap was cancelled.
    @discardableResult
    private func cancelQueuedTaps() -> Bool {
        guard queue.contains(where: { $0.tapSlot != nil }) else { return false }
        var kept: [QueuedItem] = []
        kept.reserveCapacity(queue.count)
        var cancelledAny = false
        for item in queue {
            guard let slot = item.tapSlot else {
                kept.append(item)
                continue
            }
            cancelledAny = true
            ackSlots.removeAll { $0 === slot }
            slot.resolve(.failure(DeliveryError.cancelled))
            liveTaps.remove(slot.tapSeq)
        }
        queue = kept
        resolveDrainWaiters()
        return cancelledAny
    }

    // MARK: - routing

    private func pump() {
        if stopped, isIdle {
            keepAlive = nil
            return
        }
        guard activeBarrier == nil, let head = queue.first else { return }
        switch head {
        case .barrier(let barrier):
            // Wait until every earlier byte (on `send_text` or the stream) is resolved.
            guard textDrain == nil, unacked.isEmpty else { return }
            queue.removeFirst()
            startBarrier(barrier)

        case .text:
            if let stream {
                // A `send_text` still in flight goes first; its drain hands over on return.
                guard textDrain == nil else { return }
                while writeHeadText(to: stream) {}
                return
            }
            openIfDue()
            drainText()
        }
    }

    private func startBarrier(_ barrier: Barrier) {
        activeBarrier = barrier
        Task { @MainActor [weak self] in
            let result: Result<Void, Error>
            do {
                try await barrier.operation()
                result = .success(())
            } catch {
                result = .failure(error)
            }
            guard let self else {
                barrier.slot.resolve(result)
                return
            }
            self.activeBarrier = nil
            let cancelledLater: Bool
            if case .failure = result {
                cancelledLater = self.cancelQueuedTaps()
            } else {
                cancelledLater = false
            }
            barrier.slot.resolve(result, cancelledLaterKeys: cancelledLater)
            self.finishTap(barrier.slot.tapSeq)
            self.pump()
        }
    }

    /// Writes the head of the queue if it is text; returns whether it did.
    private func writeHeadText(to stream: PaneInputChannel) -> Bool {
        guard case .text(let text, let through, _) = queue.first else { return false }
        let seq: UInt64
        do {
            seq = try stream.send(text)
        } catch {
            // The stream ended and its `.ended` event is on the way, behind any acks still
            // queued. Hold the text until that event resolves every frame in flight, then
            // send it on `send_text`.
            return false
        }
        queue.removeFirst()
        let batch = recorder.batchSent(byteCount: text.utf8.count, route: .inputStream)
        unacked.append((seq, batch, through))
        return true
    }

    private func drainText() {
        guard textDrain == nil else { return }
        textDrain = Task { @MainActor [weak self] in
            // Runs on after `stop` too: the queue then holds only handed-over taps.
            while let self, self.stream == nil, self.activeBarrier == nil,
                  case .text(let text, let through, _) = self.queue.first {
                self.queue.removeFirst()
                let batch = self.recorder.batchSent(byteCount: text.utf8.count, route: .sendText)
                // A failed batch is dropped, as ever; the recorder counts its keys lost.
                let failed: Bool
                do {
                    try await self.sendText(text)
                    failed = false
                } catch {
                    failed = true
                }
                self.recorder.batchAcked(failed: failed, through: batch)
                self.notifyAcked(through: through, failed: failed)
            }
            guard let self else { return }
            self.textDrain = nil
            // A stream that opened or a barrier queued during the last send takes over now.
            self.pump()
        }
    }

    private func openIfDue() {
        guard !stopped, let openStream, stream == nil, opening == nil, now() >= nextOpenAt else { return }
        let generation = self.generation
        opening = Task { @MainActor [weak self] in
            let channel = await openStream()
            guard let self, !self.stopped, self.generation == generation else {
                channel?.close()
                return
            }
            self.opening = nil
            guard let channel else {
                self.scheduleReopenBackoff()
                return
            }
            self.adopt(channel)
        }
    }

    private func scheduleReopenBackoff() {
        consecutiveOpenFailures += 1
        let shift = min(consecutiveOpenFailures - 1, 10)
        let delay = min(reopenAfter * pow(2.0, Double(shift)), maxReopenAfter)
        nextOpenAt = now() + delay
    }

    private func adopt(_ channel: PaneInputChannel) {
        stream = channel
        Task { @MainActor [weak self] in
            for await event in channel.events {
                guard let self else {
                    channel.close()
                    return
                }
                self.handle(event, from: channel)
            }
        }
        pump()
    }

    private func handle(_ event: PaneInputChannel.Event, from channel: PaneInputChannel) {
        guard channel === stream else { return }
        switch event {
        case .acked(let seq):
            consecutiveOpenFailures = 0
            resolveAcks(through: seq)
        case .ended(let ending):
            streamEnded(channel, failed: ending != .closed)
        }
    }

    /// Stamps the recorder's ack on the keys of every frame up to `seq`, and only those:
    /// later frames are still in flight.
    private func resolveAcks(through seq: UInt64) {
        var covered: (batch: UInt64, through: UInt64)?
        while let first = unacked.first, first.seq <= seq {
            covered = (first.batch, first.through)
            unacked.removeFirst()
        }
        if let covered {
            recorder.batchAcked(through: covered.batch)
            notifyAcked(through: covered.through, failed: false)
        }
        if unacked.isEmpty {
            pump()
        }
    }

    /// Resolves every frame in flight (acked, or else lost) and returns the pane to
    /// `send_text`.
    private func streamEnded(_ channel: PaneInputChannel, failed: Bool) {
        guard channel === stream else { return }
        resolveAcks(through: channel.ackedThrough)
        if let last = unacked.last {
            recorder.batchAcked(failed: true, through: last.batch)
            notifyAcked(through: last.through, failed: true)
        }
        unacked.removeAll()
        stream = nil
        let shouldReopenNow = reopenWhenEnded
        reopenWhenEnded = false
        if shouldReopenNow {
            nextOpenAt = -.infinity
            consecutiveOpenFailures = 0
            openIfDue()
        } else if failed {
            scheduleReopenBackoff()
        }
        pump()
    }

    private func notifyAcked(through: UInt64, failed: Bool) {
        onAcked?(through, failed)
        guard !ackSlots.isEmpty else { return }
        var resolved: [AckSlot] = []
        var remaining: [AckSlot] = []
        remaining.reserveCapacity(ackSlots.count)
        for slot in ackSlots {
            if slot.through <= through {
                resolved.append(slot)
            } else {
                remaining.append(slot)
            }
        }
        ackSlots = remaining
        guard !resolved.isEmpty else { return }
        let cancelledLater = failed ? cancelQueuedTaps() : false
        let result: Result<Void, Error> = failed ? .failure(DeliveryError.deliveryUncertain) : .success(())
        for slot in resolved {
            slot.resolve(result, cancelledLaterKeys: cancelledLater)
            liveTaps.remove(slot.tapSeq)
        }
        resolveDrainWaiters()
    }
}
