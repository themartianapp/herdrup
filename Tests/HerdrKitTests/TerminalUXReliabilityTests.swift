import XCTest
import Foundation
import Citadel
import NIOCore
@testable import HerdrKit

/// A `RequestChannelLink` wrapper that forwards to `ScriptedBridge` and records
/// `noteTimedOut()` notifications so tests can verify half-open connection drops.
private final class TimeoutRecordingLink: RequestChannelLink, @unchecked Sendable {
    let bridge: ScriptedBridge
    private let lock = NSLock()
    private var count = 0

    init(bridge: ScriptedBridge) {
        self.bridge = bridge
    }

    var timeoutNotifications: Int { lock.withLock { count } }

    func run(
        stdin: AsyncStream<ByteBuffer>,
        onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
    ) async throws {
        try await bridge.run(stdin: stdin, onOutput: onOutput)
    }

    func noteTimedOut() async {
        lock.withLock { count += 1 }
    }
}

private struct FakeRejectedOpen: Error {}
private struct FakeTransportDrop: Error {}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

private struct ScriptedSimpleLink: RequestChannelLink {
    let name: String
    let log: EventLog
    let failure: Error?
    let holdUntilStdinEnds: Bool

    init(name: String, log: EventLog, failure: Error? = nil, holdUntilStdinEnds: Bool = false) {
        self.name = name
        self.log = log
        self.failure = failure
        self.holdUntilStdinEnds = holdUntilStdinEnds
    }

    func run(
        stdin: AsyncStream<ByteBuffer>,
        onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
    ) async throws {
        log.add("run \(name)")
        if let failure { throw failure }
        await onOutput(.stdout(ByteBuffer(string: "\(name)\n")))
        if holdUntilStdinEnds {
            for await _ in stdin {}
        }
    }
}

final class TerminalUXReliabilityTests: XCTestCase {
    private let inputOpenLine = #"{"id":"open-1","method":"pane.input.stream","params":{"pane_id":"w1:p1"}}"#

    private static let acceptInputOpen: ScriptedBridge.Responder = { line in
        line.contains(#""method":"pane.input.stream""#)
            ? ScriptedBridge.reply(to: line, result: #"{"type":"ok"}"#)
            : nil
    }

    // MARK: - 1. PaneInputChannel ack-timer cancellation & fast timeouts

    /// Regression test for the doubled 30–60 s ack-timeout hang:
    /// Previously `handle(.acked)` never cancelled/cleared `timer`, so after key #1 was
    /// acked the stale timer kept running, fired on key #1 (already acked), and armed a
    /// SECOND full `ackTimeout` for key #2 (~1.8–2× ackTimeout).
    func testAckCancelsStaleTimerSoNextStalledFrameTimesOutInOneBudget() async throws {
        let bridge = ScriptedBridge(responder: Self.acceptInputOpen)
        let ackTimeoutMs: UInt64 = 200
        let channel = PaneInputChannel(
            link: bridge,
            openLine: inputOpenLine,
            openTimeout: 2_000 * ms,
            ackTimeout: ackTimeoutMs * ms,
            closeTimeout: 500 * ms
        )
        try await channel.start()

        // Key #1: sent and immediately acked.
        try channel.send("a")
        bridge.emit(#"{"seq":1,"ok":true}"#)
        var iter = channel.events.makeAsyncIterator()
        let first = await iter.next()
        XCTAssertEqual(first, .acked(1))

        // Wait 40 ms (< ackTimeout), then send key #2 and stall forever.
        // Pre-fix: old timer fires at ~200 ms (160 ms after key #2), sees lastAcked==1,
        // and arms a second 200 ms timer -> ~360 ms total.
        // Fixed: old timer was cancelled on ack #1, fresh 200 ms timer starts on key #2
        // -> times out in ~200 ms.
        try await Task.sleep(for: .milliseconds(40))
        let clock = ContinuousClock()
        let stalledAt = clock.now
        try channel.send("b")

        let ended = await iter.next()
        let elapsed = clock.now - stalledAt
        XCTAssertEqual(ended, .ended(.timedOut))
        XCTAssertLessThan(
            elapsed,
            .milliseconds(300),
            "stalled frame after an acked frame took \(elapsed); stale ack timer was not cancelled"
        )
    }

    func testPaneInputDefaultsMatchInteractiveRecoveryBudgets() {
        XCTAssertEqual(PaneInputChannel.defaultAckTimeout, 5 * 1_000_000_000)
        XCTAssertEqual(PaneInputChannel.defaultCloseTimeout, 500 * 1_000_000)
        XCTAssertEqual(PaneInputSender.defaultReopenAfter, 3)
    }

    func testPaneInputChannelTimeoutsNotifyLinkToDropDeadConnection() async throws {
        // 1) Open timeout notifies link.
        let silentOpen = TimeoutRecordingLink(bridge: ScriptedBridge { _ in nil })
        let openingChannel = PaneInputChannel(
            link: silentOpen, openLine: inputOpenLine, openTimeout: 40 * ms, ackTimeout: 200 * ms)
        do {
            try await openingChannel.start()
            XCTFail("expected open timeout")
        } catch let ending as PaneInputChannel.Ending {
            XCTAssertEqual(ending, .timedOut)
        }
        try await eventually("open timeout notified link") { silentOpen.timeoutNotifications == 1 }

        // 2) Ack timeout notifies link.
        let stalledAck = TimeoutRecordingLink(bridge: ScriptedBridge(responder: Self.acceptInputOpen))
        let liveChannel = PaneInputChannel(
            link: stalledAck, openLine: inputOpenLine, openTimeout: 2_000 * ms, ackTimeout: 50 * ms)
        try await liveChannel.start()
        try liveChannel.send("x")
        var events: [PaneInputChannel.Event] = []
        for await event in liveChannel.events { events.append(event) }
        XCTAssertEqual(events, [.ended(.timedOut)])
        try await eventually("ack timeout notified link") { stalledAck.timeoutNotifications == 1 }
    }

    @MainActor
    func testPaneInputSenderPrepareResetAndPendingPreservationAcrossSendTextError() async throws {
        final class Harness: @unchecked Sendable {
            private let lock = NSLock()
            var openAttempts = 0
            var failFirstSendText = true
            var sentTexts: [String] = []
            var clockNow: TimeInterval = 100
            func recordSend(_ text: String) -> Bool {
                lock.withLock {
                    sentTexts.append(text)
                    if failFirstSendText {
                        failFirstSendText = false
                        return true
                    }
                    return false
                }
            }
            func nextOpen() -> Int { lock.withLock { openAttempts += 1; return openAttempts } }
            var opens: Int { lock.withLock { openAttempts } }
            var texts: [String] { lock.withLock { sentTexts } }
            var now: TimeInterval { lock.withLock { clockNow } }
        }
        let harness = Harness()

        let sender = PaneInputSender(
            sendText: { text in
                if harness.recordSend(text) {
                    throw FakeTransportDrop()
                }
            },
            openStream: {
                let attempt = harness.nextOpen()
                if attempt == 1 { return nil } // first open fails -> triggers 3 s backoff
                let bridge = ScriptedBridge(responder: Self.acceptInputOpen)
                let channel = PaneInputChannel(link: bridge, openLine: #"{"id":"o","method":"pane.input.stream","params":{"pane_id":"w1:p1"}}"#)
                try? await channel.start()
                return channel
            },
            recorder: TypingLatencyRecorder(),
            now: { harness.now }
        )

        // Failed send_text must not drop subsequent pending text.
        sender.enqueue("first")
        try await eventually("first send_text attempted and failed open recorded") {
            harness.texts == ["first"] && harness.opens == 1
        }
        sender.enqueue("second")
        try await eventually("second send_text succeeded without being dropped") {
            harness.texts == ["first", "second"]
        }

        // resetStream() clears backoff and eagerly opens a fresh stream with zero keystrokes.
        sender.resetStream(reopen: true)
        try await eventually("resetStream eagerly opened channel") {
            let streaming = await sender.isStreaming
            return streaming && harness.opens == 2
        }

        // Idle closeStream() detaches immediately so a quick switch back + prepareStream() reopens at once.
        sender.closeStream()
        XCTAssertFalse(sender.isStreaming, "idle stream detaches immediately on closeStream")
        sender.prepareStream()
        try await eventually("prepareStream reopened eagerly") {
            let streaming = await sender.isStreaming
            return streaming && harness.opens == 3
        }
        sender.stop()
    }

    // MARK: - 2. RequestChannel timeout drops, CountedSharedLink MaxSessions & bulkMethods

    func testRequestChannelOpenProbeAndRequestTimeoutsNotifyLink() async throws {
        // 1) Open timeout
        var openSettings = testSettings()
        openSettings.openTimeout = 40 * ms
        let openLink = TimeoutRecordingLink(bridge: ScriptedBridge { _ in nil })
        let openChan = RequestChannel(host: "box", settings: openSettings)
        do {
            try await openChan.open(openLink)
            XCTFail("expected open timeout")
        } catch TransportError.requestTimedOut {}
        XCTAssertEqual(openLink.timeoutNotifications, 1, "open timeout must notify link")

        // 2) Probe timeout
        var probeSettings = testSettings()
        probeSettings.probeTimeout = 40 * ms
        let probeBridge = ScriptedBridge()
        let probeLink = TimeoutRecordingLink(bridge: probeBridge)
        let probeChan = RequestChannel(host: "box", settings: probeSettings)
        try await probeChan.open(probeLink)
        probeBridge.setResponder { _ in nil }
        await probeChan.markSuspect()
        let alive = await probeChan.probe()
        XCTAssertFalse(alive)
        XCTAssertEqual(probeLink.timeoutNotifications, 1, "probe timeout must notify link")

        // 3) Request timeout
        let reqBridge = ScriptedBridge()
        let reqLink = TimeoutRecordingLink(bridge: reqBridge)
        let reqChan = RequestChannel(host: "box", settings: testSettings())
        try await reqChan.open(reqLink)
        do {
            _ = try await reqChan.send(requestLine("hung"), id: "hung", timeout: 40 * ms)
            XCTFail("expected request timeout")
        } catch TransportError.requestTimedOut {}
        try await eventually("request timeout notified link") { reqLink.timeoutNotifications == 1 }
        await reqChan.close()
    }

    func testCountedSharedLinkFallsBackToDedicatedOnMaxSessionsAndDropsOnHalfOpen() async throws {
        // 1) MaxSessions refusal falls back cleanly to dedicated connection.
        let refusalLog = EventLog()
        var refusalLink = CountedSharedLink(
            shared: {
                SharedChannelSlot(
                    link: ScriptedSimpleLink(name: "shared", log: refusalLog, failure: FakeRejectedOpen()),
                    release: { refusalLog.add("release") },
                    openTimedOut: { refusalLog.add("drop") })
            },
            dedicated: {
                refusalLog.add("connect own")
                return DedicatedChannel(
                    link: ScriptedSimpleLink(name: "own", log: refusalLog),
                    close: { refusalLog.add("close own") })
            })
        refusalLink.isRefused = { $0 is FakeRejectedOpen }

        let (stdin1, sink1) = AsyncStream<ByteBuffer>.makeStream()
        sink1.finish()
        let output1 = EventLog()
        try await refusalLink.run(stdin: stdin1) { chunk in
            if case .stdout(let b) = chunk { output1.add(String(buffer: b)) }
        }
        XCTAssertEqual(output1.all, ["own\n"])
        XCTAssertEqual(refusalLog.all, ["run shared", "release", "connect own", "run own", "close own"])

        // 2) Unanswered open (`CitadelError.channelCreationFailed`) drops shared connection.
        let unansweredLog = EventLog()
        let unansweredLink = CountedSharedLink(
            shared: {
                SharedChannelSlot(
                    link: ScriptedSimpleLink(name: "shared", log: unansweredLog, failure: CitadelError.channelCreationFailed),
                    release: { unansweredLog.add("release") },
                    openTimedOut: { unansweredLog.add("drop") })
            },
            dedicated: {
                XCTFail("unanswered open must drop shared connection, not dial dedicated")
                return DedicatedChannel(link: ScriptedSimpleLink(name: "own", log: unansweredLog), close: {})
            })
        let (stdin2, sink2) = AsyncStream<ByteBuffer>.makeStream()
        sink2.finish()
        do {
            try await unansweredLink.run(stdin: stdin2) { _ in }
            XCTFail("expected channelCreationFailed")
        } catch CitadelError.channelCreationFailed {}
        XCTAssertEqual(unansweredLog.all, ["run shared", "drop", "release"])

        // 3) noteTimedOut() while running on shared connection drops shared connection.
        let timeoutLog = EventLog()
        let timeoutLink = CountedSharedLink(
            shared: {
                SharedChannelSlot(
                    link: ScriptedSimpleLink(name: "shared", log: timeoutLog, holdUntilStdinEnds: true),
                    release: { timeoutLog.add("release") },
                    openTimedOut: { timeoutLog.add("drop") })
            },
            dedicated: {
                DedicatedChannel(link: ScriptedSimpleLink(name: "own", log: timeoutLog), close: {})
            })
        let (stdin3, sink3) = AsyncStream<ByteBuffer>.makeStream()
        let runner = Task { try await timeoutLink.run(stdin: stdin3) { _ in } }
        try await eventually("shared link started") { timeoutLog.all.contains("run shared") }
        await timeoutLink.noteTimedOut()
        XCTAssertTrue(timeoutLog.all.contains("drop"), "noteTimedOut must invoke shared openTimedOut/drop")
        sink3.finish()
        try await runner.value
    }

    func testHeavyNonTypingMethodsRouteToBulkLaneAndKeepTypingInteractive() {
        for method in ["agent.list", "prompt_log.list", "gram.upload_chunk"] {
            XCTAssertEqual(
                RequestChannel.route(requestLine("b", method: method))?.lane,
                .bulk,
                "\(method) must use bulk lane so it cannot HoL-block typing"
            )
        }
        for method in ["pane.send_text", "agent.send_keys", "agent.prompt", "ping"] {
            XCTAssertEqual(
                RequestChannel.route(requestLine("i", method: method))?.lane,
                .interactive,
                "\(method) must stay on interactive lane"
            )
        }
    }

    func testLivenessProbeClassifiesAliveRemoteExitAndTimeout() async {
        let alive = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {}
        XCTAssertTrue(alive)

        let exited = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {
            throw ScriptedExit(remoteExitCode: 1)
        }
        XCTAssertTrue(exited, "a remote exit code proves sshd answered")

        let dropped = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {
            throw FakeTransportDrop()
        }
        XCTAssertFalse(dropped)

        let hung = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(40)) {
            try await Task.sleep(for: .seconds(5))
        }
        XCTAssertFalse(hung, "a hung probe must time out and return false")
    }

    // MARK: - 3. LineAccumulator cursor correctness + deterministic fuzz pass

    func testLineAccumulatorCursorHandlesChunkedUTF8CompactionAndFuzzInputs() {
        // Explicit edge cases: split multi-byte UTF-8, empty lines, >4096 compaction with remainder, flush & reuse.
        var acc = LineAccumulator()
        let emoji = Array("héllo😀\n\nworld".utf8)
        var emitted: [String] = []
        // Feed 1 byte at a time so every multi-byte sequence is split across chunks.
        for byte in emoji {
            emitted.append(contentsOf: acc.append(Data([byte])))
        }
        XCTAssertEqual(emitted, ["héllo😀", ""])
        XCTAssertTrue(acc.hasRemainder)
        XCTAssertEqual(acc.flush(), "world")
        XCTAssertFalse(acc.hasRemainder)
        XCTAssertEqual(acc.flush(), "")

        // Trigger compaction threshold (>4096 bytes consumed with non-empty remainder).
        let bigChunk = String(repeating: "a", count: 5000) + "\n" + String(repeating: "b", count: 100)
        XCTAssertEqual(acc.append(Data(bigChunk.utf8)), [String(repeating: "a", count: 5000)])
        XCTAssertTrue(acc.hasRemainder)
        XCTAssertEqual(acc.append(Data("tail\n".utf8)), [String(repeating: "b", count: 100) + "tail"])
        XCTAssertFalse(acc.hasRemainder)

        // Deterministic seeded fuzz test (300 randomized multi-line / UTF-8 / chunking inputs).
        var seed: UInt64 = 0x5EED_2026_1207
        func nextRand() -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return seed
        }
        let alphabet = ["a", "z", "\n", "\r\n", "é", "日", "😀", " ", String(repeating: "x", count: 512)]
        for _ in 0..<300 {
            let pieces = Int(nextRand() % 25)
            var payload = ""
            for _ in 0..<pieces {
                payload += alphabet[Int(nextRand() % UInt64(alphabet.count))]
            }
            let raw = Array(payload.utf8)
            var fuzzed = LineAccumulator()
            var got: [String] = []
            var offset = 0
            while offset < raw.count {
                let step = Int(nextRand() % 37) + 1
                let end = min(raw.count, offset + step)
                var buf = ByteBufferAllocator().buffer(capacity: end - offset)
                buf.writeBytes(raw[offset..<end])
                got.append(contentsOf: fuzzed.append(buf))
                offset = end
            }
            if fuzzed.hasRemainder {
                got.append(fuzzed.flush())
            }
            // Reference split: every '\n' terminates a line; trailing non-empty remainder is flushed.
            var expected: [String] = []
            var start = 0
            for idx in 0..<raw.count where raw[idx] == UInt8(ascii: "\n") {
                expected.append(String(decoding: raw[start..<idx], as: UTF8.self))
                start = idx + 1
            }
            if start < raw.count {
                expected.append(String(decoding: raw[start..<raw.count], as: UTF8.self))
            }
            XCTAssertEqual(got, expected)
            XCTAssertFalse(fuzzed.hasRemainder)
        }
    }

    // MARK: - 4. Presentation reveal DEC 2026 ceiling & focus-sync race protection

    func testPresentationRevealDeadlineOverridesSynchronizedOutputAndHoldsOtherwise() {
        // Before deadline: active DEC 2026 synchronized output holds the cover.
        XCTAssertEqual(
            TerminalPresentationReveal.evaluate(
                deadlineReached: false,
                keyboardSweepActive: false,
                geometrySettled: true,
                synchronizedOutputActive: true,
                startedOnNormalBuffer: true,
                currentBufferAlternate: false,
                quietReady: true,
                hasMatchingCompleteDraw: true,
                pendingSafeRepaint: false
            ),
            .wait
        )

        // At 1 s deadline: MUST finish even if DEC 2026 synchronized output, keyboard sweep,
        // geometry settle, or alternate buffer switch are still active.
        XCTAssertEqual(
            TerminalPresentationReveal.evaluate(
                deadlineReached: true,
                keyboardSweepActive: true,
                geometrySettled: false,
                synchronizedOutputActive: true,
                startedOnNormalBuffer: true,
                currentBufferAlternate: true,
                quietReady: false,
                hasMatchingCompleteDraw: false,
                pendingSafeRepaint: true
            ),
            .finish,
            "hard deadline must lift the resize cover even while DEC 2026 is active"
        )
    }

    func testFocusSyncBlocksDelayedSingleTapAfterScrollArrestAndProtectsInFlightFocus() {
        var sync = TerminalFocusSync()

        // 1) Scroll-arrest tap at t = 10.0 suppresses SwiftTerm's delayed singleTap (~0.3 s later).
        sync.noteScrollTapSuppressed(at: 10.0, window: 0.35)
        XCTAssertFalse(
            sync.shouldAllowBecomeFirstResponder(now: 10.30, directFocusIntended: false),
            "delayed singleTap after scrollTapIgnored must not steal first responder"
        )
        // Explicit deliberate focus clears suppression immediately.
        sync.clearScrollSuppression()
        XCTAssertTrue(sync.shouldAllowBecomeFirstResponder(now: 10.31, directFocusIntended: false))

        // 2) After a genuine focus request at t = 20.0, a stale updateUIView pass (rosterAgents tick)
        // at t = 20.05 must NOT resign first responder.
        sync.noteFocusRequested(at: 20.0)
        XCTAssertTrue(
            sync.shouldSuppressResign(
                now: 20.05,
                deliberateCollapse: false,
                isForeground: true,
                viewOnly: false,
                hasActiveSelection: false
            ),
            "stale updateUIView pass must not yank focus right after terminal became first responder"
        )

        // 3) Deliberate collapse, backgrounding, or view-only still resign immediately.
        XCTAssertFalse(
            sync.shouldSuppressResign(
                now: 20.06,
                deliberateCollapse: true,
                isForeground: true,
                viewOnly: false,
                hasActiveSelection: false
            )
        )
        sync.noteFocusRequested(at: 21.0)
        XCTAssertFalse(
            sync.shouldSuppressResign(
                now: 21.05,
                deliberateCollapse: false,
                isForeground: false,
                viewOnly: false,
                hasActiveSelection: false
            )
        )
        // Grace expires cleanly after pendingFocusGrace.
        sync.noteFocusRequested(at: 22.0)
        XCTAssertFalse(
            sync.shouldSuppressResign(
                now: 22.60,
                deliberateCollapse: false,
                isForeground: true,
                viewOnly: false,
                hasActiveSelection: false
            )
        )
    }
}
