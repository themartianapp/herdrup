import XCTest
import Foundation
import Citadel
import Crypto
import NIOCore
import NIOPosix
@preconcurrency @testable import NIOSSH
@testable import HerdrKit

/// A `RequestChannelLink` wrapper that forwards to `ScriptedBridge` and records
/// `noteTimedOut()` notifications (which trigger SSH protocol-level liveness probing).
private final class TimeoutRecordingLink: RequestChannelLink, @unchecked Sendable {
    let bridge: ScriptedBridge
    private let lock = NSLock()
    private var timeoutCount = 0

    init(bridge: ScriptedBridge) {
        self.bridge = bridge
    }

    var timeoutNotifications: Int { lock.withLock { timeoutCount } }

    func run(
        stdin: AsyncStream<ByteBuffer>,
        onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
    ) async throws {
        try await bridge.run(stdin: stdin, onOutput: onOutput)
    }

    func noteTimedOut() async {
        lock.withLock { timeoutCount += 1 }
    }
}

/// Inbound TCP handler placed ahead of `NIOSSHHandler` on a test server to simulate
/// a blackholed/half-open TCP socket: when `blackholed` is true, client bytes are
/// silently discarded without closing the TCP connection.
private final class BlackholeSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var dropped = false
    var isBlackholed: Bool { lock.withLock { dropped } }
    func setBlackholed(_ value: Bool) { lock.withLock { dropped = value } }
}

private final class BlackholeInboundHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    private let state: BlackholeSwitch

    init(state: BlackholeSwitch) { self.state = state }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !state.isBlackholed else { return }
        context.fireChannelRead(data)
    }
}

/// Child channel handler that records every `ExecRequest` and hangs forever on it
/// (simulating a stalled login shell or `ForceCommand`), proving SSH-level liveness
/// never invokes `/bin/sh` or waits on remote command completion.
private final class HangingExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let onExec: @Sendable (String) -> Void
    init(onExec: @escaping @Sendable (String) -> Void) { self.onExec = onExec }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exec = event as? SSHChannelRequestEvent.ExecRequest {
            onExec(exec.command)
            // Deliberately send NO exit status and NO close — hang forever!
            return
        }
        context.fireUserInboundEventTriggered(event)
    }
}

/// Child channel handler simulating a herdr host over real SSH:
/// - `api-bridge --multi`: channel #1 answers initial open `ping`, then stalls forever
///   (including on follow-up `probe()` pings); channel #2+ answers all requests normally.
/// - `remote-api-bridge`: answers ordinary requests and the `pane.input.stream` open line,
///   then stalls all input frame ACKs.
/// - any other exec (`sibling` check): replies `"sibling-ok\n"` and exits 0.
private final class StallingHerdrExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    fileprivate final class State: @unchecked Sendable {
        private let lock = NSLock()
        var multiChannelOpens = 0
        var siblingExecCount = 0
        func nextMultiChannel() -> Int {
            lock.withLock { multiChannelOpens += 1; return multiChannelOpens }
        }
        func noteSiblingExec() { lock.withLock { siblingExecCount += 1 } }
        var siblings: Int { lock.withLock { siblingExecCount } }
    }

    static func makeSharedState() -> SharedState { SharedState() }

    final class SharedState: @unchecked Sendable {
        fileprivate let inner = State()
        var siblingExecCount: Int { inner.siblings }
    }

    private enum Mode {
        case none
        case stalledFirstMulti(answeredInitialPing: Bool)
        case healthyMulti
        case stalledPaneInput(answeredOpen: Bool)
    }

    private let shared: State
    private var mode: Mode = .none
    private var lines = LineAccumulator()

    init(shared: SharedState) { self.shared = shared.inner }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let exec = event as? SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        if exec.command.contains("api-bridge --multi") {
            let n = shared.nextMultiChannel()
            mode = (n == 1) ? .stalledFirstMulti(answeredInitialPing: false) : .healthyMulti
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            return
        }
        if exec.command.contains("remote-api-bridge") {
            mode = .stalledPaneInput(answeredOpen: false)
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            return
        }
        // Per-request exec or sibling command: answer immediately.
        shared.noteSiblingExec()
        context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        let reply: String
        if exec.command.contains("api-bridge") {
            let req = ScriptedHost.request(in: exec.command)
            if req.contains(#""method":"ping""#) {
                reply = ScriptedBridge.reply(
                    to: req,
                    result: #"{"type":"pong","version":"0.9.3","protocol":1,"capabilities":{"api_bridge_multi":true}}"#
                ) + "\n"
            } else {
                reply = ScriptedBridge.reply(to: req, result: #"{"ok":true,"via":"exec"}"#) + "\n"
            }
        } else {
            reply = "sibling-ok\n"
        }
        var buf = context.channel.allocator.buffer(capacity: reply.utf8.count)
        buf.writeString(reply)
        context.write(self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))), promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0), promise: nil)
        context.flush()
        context.close(promise: nil)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let packet = self.unwrapInboundIn(data)
        guard packet.type == .channel, case .byteBuffer(let bytes) = packet.data else { return }
        for line in lines.append(bytes) {
            handleLine(line, context: context)
        }
    }

    private func handleLine(_ line: String, context: ChannelHandlerContext) {
        switch mode {
        case .none:
            return
        case .stalledFirstMulti(let answeredInitialPing):
            // Answer ONLY the first open ping; stall every subsequent request AND probe ping!
            if !answeredInitialPing, line.contains(#""method":"ping""#) {
                mode = .stalledFirstMulti(answeredInitialPing: true)
                sendStdout(ScriptedBridge.reply(to: line, result: #"{"pong":true}"#) + "\n", context: context)
            }
        case .healthyMulti:
            let reply = line.contains(#""method":"ping""#)
                ? ScriptedBridge.reply(to: line, result: #"{"pong":true}"#)
                : ScriptedBridge.reply(to: line, result: #"{"ok":true,"via":"multi-2"}"#)
            sendStdout(reply + "\n", context: context)
        case .stalledPaneInput(let answeredOpen):
            if !answeredOpen, line.contains(#""method":"agent.list""#) || line.contains(#""method":"ping""#) {
                let result = line.contains("agent.list") ? #"{"type":"agent_list","agents":[]}"# : #"{"type":"pong"}"#
                let reply = ScriptedBridge.reply(to: line, result: result)
                sendStdout("{\"id\":\"other\"}\n" + String(reply.dropLast()), context: context)
                sendStdout(String(reply.suffix(1)) + "\n", context: context)
                return
            }
            // Answer ONLY pane.input.stream open; stall every input frame ACK forever!
            if !answeredOpen, line.contains(#""method":"pane.input.stream""#) {
                mode = .stalledPaneInput(answeredOpen: true)
                sendStdout(ScriptedBridge.reply(to: line, result: #"{"type":"ok"}"#) + "\n", context: context)
            }
        }
    }

    private func sendStdout(_ text: String, context: ChannelHandlerContext) {
        var buf = context.channel.allocator.buffer(capacity: text.utf8.count)
        buf.writeString(text)
        context.writeAndFlush(
            self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))),
            promise: nil
        )
    }
}

private struct FakeRejectedOpen: Error {}
private struct FakeTransportDrop: Error {}

/// In-process NIOSSH server auth delegate for deterministic keepalive tests.
private final class KeepaliveTestAnyPassword: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password
    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        responsePromise.succeed(.success)
    }
}

/// Coordinates an in-process NIOSSH server to test global-request liveness probe fallback
/// paths: holding `cancel-tcpip-forward` global-request responses while a sibling channel
/// delivers inbound SSH bytes, confirmation probing after recent inbound activity, and
/// counting periodic keepalive global requests.
private final class RekeyProbeServerState: GlobalRequestDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    private var holdRemaining = 0
    private var heldPromises: [EventLoopPromise<GlobalRequest.TCPForwardingResponse>] = []
    private var siblingChannel: Channel?

    var globalRequests: Int { lock.withLock { requests } }
    var heldRequestCount: Int { lock.withLock { heldPromises.count } }

    func setHoldNextGlobalRequests(_ count: Int) {
        lock.withLock { holdRemaining = count }
    }

    func registerSiblingChannel(_ channel: Channel) {
        lock.withLock { siblingChannel = channel }
    }

    func tcpForwardingRequest(
        _ request: GlobalRequest.TCPForwardingRequest,
        handler: NIOSSHHandler,
        promise: EventLoopPromise<GlobalRequest.TCPForwardingResponse>
    ) {
        let (shouldHold, earlierPromises): (Bool, [EventLoopPromise<GlobalRequest.TCPForwardingResponse>]) = lock.withLock {
            requests += 1
            if holdRemaining > 0 {
                holdRemaining -= 1
                heldPromises.append(promise)
                return (true, [])
            }
            // RFC 4254 §4: respond in FIFO order by draining any previously held request first.
            let earlier = heldPromises
            heldPromises.removeAll()
            return (false, earlier)
        }
        guard !shouldHold else { return }
        for earlier in earlierPromises {
            earlier.fail(NIOSSHError.unsupportedGlobalRequest)
        }
        promise.fail(NIOSSHError.unsupportedGlobalRequest)
    }

    func pushSiblingLine(_ line: String) {
        let channel: Channel? = lock.withLock { siblingChannel }
        guard let channel else { return }
        channel.eventLoop.execute {
            guard channel.isActive else { return }
            var buf = channel.allocator.buffer(capacity: line.utf8.count)
            buf.writeString(line)
            channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buf)), promise: nil)
        }
    }

    func releaseHeldPromises() {
        let promises: [EventLoopPromise<GlobalRequest.TCPForwardingResponse>] = lock.withLock {
            let current = heldPromises
            heldPromises.removeAll()
            return current
        }
        for promise in promises {
            promise.fail(NIOSSHError.unsupportedGlobalRequest)
        }
    }
}

private final class RekeySiblingExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let state: RekeyProbeServerState
    init(state: RekeyProbeServerState) { self.state = state }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard event is SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        state.registerSiblingChannel(context.channel)
        context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        var buf = context.channel.allocator.buffer(capacity: 16)
        buf.writeString("ready\n")
        context.writeAndFlush(
            self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))),
            promise: nil
        )
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

/// Snapshot of `NIOSSHHandler`'s internal channel multiplexer and global-request queues,
/// read on the parent `Channel`'s event loop via `Mirror`.
private struct SSHHandlerQueueCounts: Equatable, Sendable {
    let multiplexerChannels: Int
    let pendingChannelInitializations: Int
    let pendingGlobalRequests: Int
    let pendingGlobalRequestResponses: Int

    static func inspect(on parentChannel: Channel) async throws -> SSHHandlerQueueCounts {
        try await parentChannel.eventLoop.submit {
            let sshHandler = try parentChannel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            let handlerMirror = Mirror(reflecting: sshHandler)

            func childValue(_ label: String, in mirror: Mirror) -> Any? {
                mirror.children.first(where: { $0.label == label })?.value
            }

            func collectionCount(_ value: Any?) -> Int {
                guard let value else { return -1 }
                if let collection = value as? any Collection {
                    return collection.count
                }
                return -1
            }

            let muxChannelsCount: Int
            if let muxAny = childValue("multiplexer", in: handlerMirror),
               let unwrappedMux = Mirror(reflecting: muxAny).children.first?.value,
               let channels = childValue("channels", in: Mirror(reflecting: unwrappedMux)) {
                muxChannelsCount = collectionCount(channels)
            } else {
                muxChannelsCount = -1
            }

            return SSHHandlerQueueCounts(
                multiplexerChannels: muxChannelsCount,
                pendingChannelInitializations: collectionCount(childValue("pendingChannelInitializations", in: handlerMirror)),
                pendingGlobalRequests: collectionCount(childValue("pendingGlobalRequests", in: handlerMirror)),
                pendingGlobalRequestResponses: collectionCount(childValue("pendingGlobalRequestResponses", in: handlerMirror))
            )
        }.get()
    }
}

/// Event-loop-safe inbound packet gate placed ahead of the test server's `NIOSSHHandler` so
/// a test can trigger a real server-initiated SSH rekey (`_rekey()`), deterministically hold
/// the client's `KEXINIT` + `KEXDH_INIT` reply while the client is guaranteed to be in
/// `.rekeying`, and then release the held packets to complete the real key exchange.
private final class RekeyGateState: @unchecked Sendable {
    private let lock = NSLock()
    private var holding = false
    private var heldCount = 0
    private var serverChannel: Channel?

    var isHolding: Bool { lock.withLock { holding } }
    var heldPacketCount: Int { lock.withLock { heldCount } }

    func register(channel: Channel) {
        lock.withLock { serverChannel = channel }
    }

    func noteHeldPacket() {
        lock.withLock { heldCount += 1 }
    }

    func beginHold() {
        lock.withLock {
            holding = true
            heldCount = 0
        }
    }

    func triggerServerRekey() async throws {
        guard let channel = lock.withLock({ serverChannel }) else {
            throw ChannelError.ioOnClosedChannel
        }
        try await channel.eventLoop.submit {
            let sshHandler = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
            try sshHandler._rekey()
        }.get()
    }

    func release() async throws {
        lock.withLock { holding = false }
        guard let channel = lock.withLock({ serverChannel }) else { return }
        try await channel.eventLoop.submit {
            let gate = try channel.pipeline.syncOperations.handler(type: RekeyGateInboundHandler.self)
            gate.flushHeldOnEventLoop()
        }.get()
    }

    func inspectServerSSHHandler() async throws -> SSHHandlerQueueCounts {
        guard let channel = lock.withLock({ serverChannel }) else {
            throw ChannelError.ioOnClosedChannel
        }
        return try await SSHHandlerQueueCounts.inspect(on: channel)
    }
}

private final class RekeyGateInboundHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer

    private let state: RekeyGateState
    private var context: ChannelHandlerContext?
    private var heldBuffers: [ByteBuffer] = []

    init(state: RekeyGateState) { self.state = state }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        state.register(channel: context.channel)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if state.isHolding {
            heldBuffers.append(self.unwrapInboundIn(data))
            state.noteHeldPacket()
            return
        }
        context.fireChannelRead(data)
    }

    func flushHeldOnEventLoop() {
        guard let context, !heldBuffers.isEmpty else { return }
        let buffered = heldBuffers
        heldBuffers.removeAll()
        for buf in buffered {
            context.fireChannelRead(self.wrapInboundOut(buf))
        }
        context.fireChannelReadComplete()
    }
}

/// Simple echo/ready exec handler for real-rekey tests:
/// - `hold-stream`: replies `"stream-ready\n"` and stays open until client closes stdin.
/// - any other command: replies `"ok:<command>\n"`, exits 0, and closes the channel.
private final class RealRekeyEchoExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let exec = event as? SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        if exec.command.contains("hold-stream") {
            var buf = context.channel.allocator.buffer(capacity: 16)
            buf.writeString("stream-ready\n")
            context.writeAndFlush(
                self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))),
                promise: nil
            )
            return
        }
        let reply = "ok:\(exec.command)\n"
        var buf = context.channel.allocator.buffer(capacity: reply.utf8.count)
        buf.writeString(reply)
        context.write(self.wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buf))), promise: nil)
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0), promise: nil)
        context.flush()
        context.close(promise: nil)
    }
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
        // F6: preserve 5 s close drain budget so healthy slow links finish in-flight ACKs cleanly.
        XCTAssertEqual(PaneInputChannel.defaultCloseTimeout, 5 * 1_000_000_000)
        XCTAssertEqual(PaneInputSender.defaultReopenAfter, 3)
    }

    /// F6 regression: a healthy slow link (600 ms RTT) must complete draining its
    /// in-flight ACK during `close()` without timing out or reporting a false key loss.
    @MainActor
    func testCloseDrainCompletesHealthySlowAckAt600msWithoutFalseLoss() async throws {
        let bridge = ScriptedBridge(responder: Self.acceptInputOpen)
        let channel = PaneInputChannel(link: bridge, openLine: inputOpenLine)
        try await channel.start()

        try channel.send("slow")
        channel.close()

        // Deliver the ACK after 600 ms (past the old 500 ms closeTimeout, well inside 5 s).
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            bridge.emit(#"{"seq":1,"ok":true}"#)
        }

        var events: [PaneInputChannel.Event] = []
        for await event in channel.events { events.append(event) }
        XCTAssertEqual(events, [.acked(1), .ended(.closed)])
        XCTAssertEqual(channel.ackedThrough, 1)

        // Same invariant through PaneInputSender: closeStream() with an in-flight frame
        // waits for the 600 ms ACK and reports failed == false.
        let bridge2 = ScriptedBridge(responder: Self.acceptInputOpen)
        let channel2 = PaneInputChannel(link: bridge2, openLine: inputOpenLine)
        try await channel2.start()
        final class AckBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(UInt64, Bool)] = []
            func add(_ pair: (UInt64, Bool)) { lock.withLock { items.append(pair) } }
            var all: [(UInt64, Bool)] { lock.withLock { items } }
        }
        let ackResults = AckBox()
        let sender = PaneInputSender(
            sendText: { _ in },
            openStream: { channel2 },
            recorder: TypingLatencyRecorder()
        )
        sender.onAcked = { through, failed in ackResults.add((through, failed)) }
        sender.prepareStream()
        try await eventually("sender adopted channel2") { await sender.isStreaming }

        let ticket = sender.enqueue("z")
        sender.closeStream()
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            bridge2.emit(#"{"seq":1,"ok":true}"#)
        }
        try await eventually("600 ms close drain resolved cleanly") {
            ackResults.all.count == 1
        }
        XCTAssertEqual(ackResults.all.first?.0, ticket)
        XCTAssertEqual(ackResults.all.first?.1, false, "healthy 600 ms close drain must not report key loss")
        sender.stop()
    }

    /// F8 regression: generation check + terminal transition in `PaneInputChannel` are atomic
    /// under one lock acquisition so a stale timer callback cannot clobber an open or acked channel.
    func testPaneInputChannelStaleTimerGenerationsCannotClobberLiveState() async throws {
        // 1) Stale open timer firing after `.opened` must NOT end the channel.
        let bridge = ScriptedBridge(responder: Self.acceptInputOpen)
        let channel = PaneInputChannel(
            link: bridge, openLine: inputOpenLine, openTimeout: 5_000 * ms, ackTimeout: 5_000 * ms)
        try await channel.start()
        let openGenBefore = channel.currentTimerGenerationForTesting &- 1
        channel.openDeadlinePassed(generation: openGenBefore)
        // Channel must still be open and accept frames.
        let seq1 = try channel.send("a")
        XCTAssertEqual(seq1, 1)

        // 2) Stale ack timer firing after ACK 1 arrived must NOT end the channel.
        let ack1Gen = channel.currentTimerGenerationForTesting
        bridge.emit(#"{"seq":1,"ok":true}"#)
        var iter = channel.events.makeAsyncIterator()
        let firstAck = await iter.next()
        XCTAssertEqual(firstAck, .acked(1))
        channel.ackDeadlinePassed(1, generation: ack1Gen)
        let seq2 = try channel.send("b")
        XCTAssertEqual(seq2, 2)

        // 3) Stale close timer firing after final ACK drained must NOT clobber state.
        channel.close()
        let closeGen = channel.currentTimerGenerationForTesting
        bridge.emit(#"{"seq":2,"ok":true}"#)
        let secondAck = await iter.next()
        let closedEvent = await iter.next()
        XCTAssertEqual(secondAck, .acked(2))
        XCTAssertEqual(closedEvent, .ended(.closed))
        channel.closeDeadlinePassed(generation: closeGen)
        XCTAssertEqual(channel.ackedThrough, 2)

        // 4) Matching ack generation with unacked frame atomically ends with `.timedOut`.
        let bridge2 = ScriptedBridge(responder: Self.acceptInputOpen)
        let channel2 = PaneInputChannel(
            link: bridge2, openLine: inputOpenLine, openTimeout: 5_000 * ms, ackTimeout: 5_000 * ms)
        try await channel2.start()
        try channel2.send("hung")
        let liveAckGen = channel2.currentTimerGenerationForTesting
        channel2.ackDeadlinePassed(1, generation: liveAckGen)
        var events2: [PaneInputChannel.Event] = []
        for await e in channel2.events { events2.append(e) }
        XCTAssertEqual(events2, [.ended(.timedOut)])
    }

    /// F3 + F4 + F5 regression:
    /// - Named-agent `.intent` keycaps stay on `.keys` (`agent.send_keys`), never raw PTY bytes;
    ///   raw sequences / unmanaged `.rawKeys` produce `.rawText` eligible for `PaneInputSender`.
    /// - `PaneInputSender.send(_:)` awaits ACK, throws `DeliveryError.deliveryUncertain` on
    ///   unacked stream failure or `send_text` error, and throws `DeliveryError.stopped` on `stop()`.
    /// - Chaining RPC (`.keys`) and `PaneInputSender.send(_:)` on one task boundary preserves strict order.
    @MainActor
    func testControlBarRoutingOrderingAndDeliveryUncertainty() async throws {
        let router = InputRouter()
        let agentJSON = #"{"id":"x","result":{"agents":[{"pane_id":"w1:p1","name":"a1","agent":"claude"}]}}"#
        let namedAgent = try JSONDecoder().decode(ResultEnvelope<AgentListResult>.self, from: Data(agentJSON.utf8)).result.agents[0]
        // F3: named-agent intent `.key("Tab")` stays `.keys`, whereas `.rawSequence` is `.rawText`.
        XCTAssertEqual(
            router.plan(action: .key("Tab"), pane: "w1:p1", mode: router.mode(for: namedAgent, inChat: false)),
            .keys(pane: "w1:p1", ["Tab"])
        )
        XCTAssertEqual(
            router.plan(action: .rawSequence("\u{1b}[Z"), pane: "w1:p1", mode: router.mode(for: namedAgent, inChat: false)),
            .rawText(pane: "w1:p1", "\u{1b}[Z")
        )

        // F5: send(_:) resolves on stream ACK and throws deliveryUncertain on unacked drop.
        let bridge = ScriptedBridge(responder: Self.acceptInputOpen)
        let channel = PaneInputChannel(
            link: bridge, openLine: inputOpenLine, openTimeout: 2_000 * ms, ackTimeout: 80 * ms)
        try await channel.start()
        let sender = PaneInputSender(
            sendText: { _ in throw FakeTransportDrop() },
            openStream: { channel },
            recorder: TypingLatencyRecorder()
        )
        sender.prepareStream()
        try await eventually("stream open") { await sender.isStreaming }

        // 1) Acked frame succeeds.
        let ackTask = Task { try await sender.send("\u{1b}[Z") }
        try await eventually("frame written") { bridge.requests.count == 2 }
        bridge.emit(#"{"seq":1,"ok":true}"#)
        try await ackTask.value

        // 2) Unacked frame that times out throws `deliveryUncertain` (never silent success).
        do {
            try await sender.send("\u{03}")
            XCTFail("expected deliveryUncertain when stream times out without ACK")
        } catch let error as PaneInputSender.DeliveryError {
            XCTAssertEqual(error, .deliveryUncertain)
        }

        // 3) Fallback `send_text` failure also throws `deliveryUncertain`.
        do {
            try await sender.send("\r")
            XCTFail("expected deliveryUncertain when fallback send_text throws")
        } catch let error as PaneInputSender.DeliveryError {
            XCTAssertEqual(error, .deliveryUncertain)
        }

        // 4) F4: single ordering boundary prevents `Shift-Tab` (PaneInputSender) from overtaking
        // `Tab` (agent.send_keys RPC) and prevents `Tab` from overtaking `Shift-Tab`.
        let orderLog = EventLog()
        let bridge2 = ScriptedBridge(responder: Self.acceptInputOpen)
        let channel2 = PaneInputChannel(link: bridge2, openLine: inputOpenLine)
        try await channel2.start()
        let orderedSender = PaneInputSender(
            sendText: { _ in },
            openStream: { channel2 },
            recorder: TypingLatencyRecorder()
        )
        orderedSender.prepareStream()
        try await eventually("orderedSender streaming") { await orderedSender.isStreaming }

        var keySendTask: Task<Void, Never>?
        // Tap 1: Tab via agent.send_keys (slow 60 ms RPC)
        let prev1 = keySendTask
        let t1 = Task { @MainActor in
            if let prev1 { await prev1.value }
            orderLog.add("rpc-tab-start")
            try? await Task.sleep(for: .milliseconds(60))
            orderLog.add("rpc-tab-done")
        }
        keySendTask = t1
        // Tap 2: Shift-Tab via PaneInputSender (must wait for Tab RPC!)
        let prev2 = keySendTask
        let t2 = Task { @MainActor in
            if let prev2 { await prev2.value }
            orderLog.add("stream-stab-start")
            try? await orderedSender.send("\u{1b}[Z")
            orderLog.add("stream-stab-done")
        }
        keySendTask = t2
        // Tap 3: Enter via agent.send_keys (must wait for Shift-Tab ACK!)
        let prev3 = keySendTask
        let t3 = Task { @MainActor in
            if let prev3 { await prev3.value }
            orderLog.add("rpc-enter-start")
        }
        keySendTask = t3

        try await eventually("stream-stab written after rpc-tab") { bridge2.requests.count == 2 }
        // Before Shift-Tab is acked, Enter must NOT have started!
        try? await Task.sleep(for: .milliseconds(25))
        XCTAssertFalse(orderLog.all.contains("rpc-enter-start"), "RPC must not overtake unacked stream keycap")
        bridge2.emit(#"{"seq":1,"ok":true}"#)
        await t3.value
        XCTAssertEqual(orderLog.all, [
            "rpc-tab-start", "rpc-tab-done",
            "stream-stab-start", "stream-stab-done",
            "rpc-enter-start",
        ])

        // 5) stop() while awaiting ACK resumes with DeliveryError.stopped (no hang).
        let stopTask = Task { try await orderedSender.send("x") }
        try await eventually("second frame written") { bridge2.requests.count == 3 }
        orderedSender.stop()
        do {
            try await stopTask.value
            XCTFail("expected stopped error")
        } catch let error as PaneInputSender.DeliveryError {
            XCTAssertEqual(error, .stopped)
        }
        sender.stop()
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
        // 1) Open timeout notifies link asynchronously (triggers SSH-level probe, never blind drop).
        var openSettings = testSettings()
        openSettings.openTimeout = 40 * ms
        let openLink = TimeoutRecordingLink(bridge: ScriptedBridge { _ in nil })
        let openChan = RequestChannel(host: "box", settings: openSettings)
        do {
            try await openChan.open(openLink)
            XCTFail("expected open timeout")
        } catch TransportError.requestTimedOut {}
        try await eventually("open timeout notified link") { openLink.timeoutNotifications == 1 }

        // 2) Probe timeout notifies link asynchronously and closes ONLY this lane.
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
        try await eventually("probe timeout notified link") { probeLink.timeoutNotifications == 1 }

        // 3) F1: Single request expiry (`expire`) marks lane suspect, fails ONLY that request,
        //    triggers async SSH probe via `noteTimedOut()`, and leaves healthy replies intact.
        let reqBridge = ScriptedBridge { line in
            if line.contains(#""id":"fast""#) {
                return ScriptedBridge.reply(to: line, result: #"{"ok":true}"#)
            }
            if line.contains(#""method":"ping""#) {
                return ScriptedBridge.reply(to: line, result: #"{"pong":true}"#)
            }
            return nil // "hung" never replies
        }
        let reqLink = TimeoutRecordingLink(bridge: reqBridge)
        let reqChan = RequestChannel(host: "box", settings: testSettings())
        try await reqChan.open(reqLink)
        do {
            _ = try await reqChan.send(requestLine("hung"), id: "hung", timeout: 40 * ms)
            XCTFail("expected request timeout")
        } catch TransportError.requestTimedOut {}
        try await eventually("request timeout requested async probe") { reqLink.timeoutNotifications == 1 }
        // Healthy request on the same channel still succeeds!
        let fastReply = try await reqChan.send(requestLine("fast"), id: "fast", timeout: 500 * ms)
        XCTAssertTrue(fastReply.contains(#""id":"fast""#))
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

        // 3) noteTimedOut() on a shared slot ONLY probes SSH liveness (never directly calls openTimedOut/drop).
        let timeoutLog = EventLog()
        let timeoutLink = CountedSharedLink(
            shared: {
                SharedChannelSlot(
                    link: ScriptedSimpleLink(name: "shared", log: timeoutLog, holdUntilStdinEnds: true),
                    release: { timeoutLog.add("release") },
                    openTimedOut: { timeoutLog.add("drop") },
                    channelTimedOut: { timeoutLog.add("probe") })
            },
            dedicated: {
                DedicatedChannel(link: ScriptedSimpleLink(name: "own", log: timeoutLog), close: {})
            })
        let (stdin3, sink3) = AsyncStream<ByteBuffer>.makeStream()
        let runner = Task { try await timeoutLink.run(stdin: stdin3) { _ in } }
        try await eventually("shared link started") { timeoutLog.all.contains("run shared") }
        await timeoutLink.noteTimedOut()
        await timeoutLink.noteTimedOut()
        XCTAssertEqual(timeoutLog.all.filter { $0 == "probe" }.count, 2, "noteTimedOut on shared slot must trigger SSH liveness probe repeatedly")
        XCTAssertFalse(timeoutLog.all.contains("drop"), "F1/F2: upper-layer noteTimedOut must NEVER blindly drop shared SSH")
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

    func testLivenessProbeClassifiesSuccessTransportDropAndTimeout() async {
        let alive = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {}
        XCTAssertTrue(alive)

        // F20: exec-era errors are no longer treated as alive probe responses; only
        // bare-channel-open confirmation or `NIOSSHError.channelSetupRejected` (tested
        // end-to-end below) proves liveness.
        let exited = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {
            throw ScriptedExit(remoteExitCode: 1)
        }
        XCTAssertFalse(exited, "F20: bare channel-open probe must not classify exec-era errors as alive")

        let oversized = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {
            throw CitadelError.commandOutputTooLarge
        }
        XCTAssertFalse(oversized, "F20: bare channel-open probe must not classify exec-era errors as alive")

        let dropped = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(200)) {
            throw FakeTransportDrop()
        }
        XCTAssertFalse(dropped)

        let hung = await SSHConnectionCore.runLivenessProbe(timeout: .milliseconds(40)) {
            try await Task.sleep(for: .seconds(5))
        }
        XCTAssertFalse(hung, "a hung probe must time out and return false")
    }

    /// F3 end-to-end loopback regression:
    /// 1) SSH-level liveness probe opens a bare `.session` channel (`SSH_MSG_CHANNEL_OPEN`)
    ///    and immediately closes it upon confirmation — NEVER invoking `/bin/sh` or `ExecRequest`,
    ///    so a hanging login shell / `ForceCommand` keeps the healthy `SSHClient` alive.
    /// 2) `MaxSessions` channel refusal (`channelSetupRejected`) still proves `sshd` answered
    ///    at the SSH layer and keeps the `SSHClient` alive.
    /// 3) A blackholed/half-open TCP socket times out within the probe budget, drops `SSHClient`,
    ///    and bumps `transportGeneration`.
    func testSSHProtocolLivenessProbeNeverInvokesExecAndHandlesMaxSessionsAndBlackhole() async throws {
        // 1) Stalled exec server + blackhole switch.
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let auth = KeepaliveTestAnyPassword()
        let blackhole = BlackholeSwitch()
        let execCommands = EventLog()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        BlackholeInboundHandler(state: blackhole),
                        NIOSSHHandler(
                            role: .server(SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: auth)),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: { childChannel, channelType in
                                guard channelType == .session else {
                                    return childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                                }
                                return childChannel.eventLoop.makeCompletedFuture {
                                    try childChannel.pipeline.syncOperations.addHandler(
                                        HangingExecHandler { cmd in execCommands.add(cmd) }
                                    )
                                }
                            }
                        )
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(server.localAddress?.port.flatMap { UInt16(exactly: $0) })

        let credentials = SSHCredentials(
            host: "127.0.0.1", port: port, username: "u", password: "p", remoteSocketPath: "")
        let core = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .milliseconds(300))
        do {
            let clientBefore = try await core.connectedClientID()
            XCTAssertEqual(core.transportGeneration, 0)

            // Probe #1: bare SSH session open succeeds immediately without any ExecRequest.
            let droppedHealthy = await core.probeAndDropIfDead()
            XCTAssertFalse(droppedHealthy, "F3: healthy sshd must answer bare session open even if exec would hang")
            let clientAfterHealthy = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterHealthy, "F3: healthy SSHClient must remain unchanged")
            XCTAssertEqual(execCommands.all, [], "F3: SSH liveness probe must NEVER invoke /bin/sh or ExecRequest")
            XCTAssertEqual(core.transportGeneration, 0)

            // Probe #2: blackhole TCP socket -> probe must time out within budget and drop client.
            blackhole.setBlackholed(true)
            let clock = ContinuousClock()
            let started = clock.now
            let droppedBlackhole = await core.probeAndDropIfDead(timeout: .milliseconds(250))
            let elapsed = clock.now - started
            XCTAssertTrue(droppedBlackhole, "F3: blackholed/half-open SSH socket must be dropped")
            XCTAssertLessThan(elapsed, .seconds(2), "F3: blackhole probe must finish near timeout budget")
            XCTAssertEqual(core.transportGeneration, 1, "F11: drop must bump transportGeneration")

            // Unfreeze blackhole -> next connectedClientID() opens a fresh SSHClient.
            blackhole.setBlackholed(false)
            let clientReconnected = try await core.connectedClientID()
            XCTAssertNotEqual(clientBefore, clientReconnected, "dropped client must be replaced on reconnect")
        } catch {
            await core.close()
            try? await server.close()
            throw error
        }
        await core.close()
        try await server.close()

        // 2) MaxSessions-full server: rejects all `.session` channel opens with CHANNEL_OPEN_FAILURE.
        let fullServer = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: auth)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { childChannel, _ in
                            childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                        }
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let fullPort = try XCTUnwrap(fullServer.localAddress?.port.flatMap { UInt16(exactly: $0) })
        let fullCore = SSHConnectionCore(
            credentials: SSHCredentials(
                host: "127.0.0.1", port: fullPort, username: "u", password: "p", remoteSocketPath: ""),
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .seconds(2))
        do {
            let clientBefore = try await fullCore.connectedClientID()
            let dropped = await fullCore.probeAndDropIfDead()
            XCTAssertFalse(dropped, "F3: channelSetupRejected (MaxSessions full) proves sshd answered at SSH layer")
            let clientAfter = try await fullCore.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfter, "MaxSessions refusal must retain the same SSHClient")
            XCTAssertEqual(fullCore.transportGeneration, 0)
        } catch {
            await fullCore.close()
            try? await fullServer.close()
            throw error
        }
        await fullCore.close()
        try await fullServer.close()
    }

    /// F1 (round 3) end-to-end loopback regression for SSH liveness fallback & periodic ticks:
    /// 1) When a global-request probe reply is delayed beyond the first timeout, inbound TCP bytes
    ///    arriving from `sshd` AFTER `probeStartNs` prove the connection alive and retain `SSHClient`.
    /// 2) When `sshd` sent inbound bytes just BEFORE `probeStartNs` and zero bytes arrive during
    ///    the first probe timeout, one confirmation probe succeeds and retains `SSHClient`.
    /// 3) Periodic `startKeepalive` ticks skip redundant global-request probes while inbound TCP
    ///    bytes arrive within `keepaliveInterval`, yet still detect and drop a blackholed socket.
    func testSSHKeepaliveSurvivesRekeyChannelOpenDropWithInboundActivityAndConfirmation() async throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let auth = KeepaliveTestAnyPassword()
        let blackhole = BlackholeSwitch()
        let serverState = RekeyProbeServerState()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        BlackholeInboundHandler(state: blackhole),
                        NIOSSHHandler(
                            role: .server(SSHServerConfiguration(
                                hostKeys: [hostKey],
                                userAuthDelegate: auth,
                                globalRequestDelegate: serverState
                            )),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: { childChannel, channelType in
                                guard channelType == .session else {
                                    return childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                                }
                                return childChannel.eventLoop.makeCompletedFuture {
                                    try childChannel.pipeline.syncOperations.addHandler(
                                        RekeySiblingExecHandler(state: serverState)
                                    )
                                }
                            }
                        )
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(server.localAddress?.port.flatMap { UInt16(exactly: $0) })

        let credentials = SSHCredentials(
            host: "127.0.0.1", port: port, username: "u", password: "p", remoteSocketPath: "")
        let core = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .milliseconds(250))
        let transport = CitadelTransport(credentials: credentials, connection: core, backend: .ssh(core))

        let received = EventLog()
        let streamTask = Task {
            do {
                for try await line in transport.stream(requestLine("sib", method: "events.subscribe")) {
                    received.add(line)
                }
            } catch {}
        }

        do {
            try await eventually("sibling SSH stream established") {
                received.all.contains("ready")
            }
            let clientBefore = try await core.connectedClientID()
            XCTAssertEqual(core.transportGeneration, 0)

            // 1) Hold the probe's global-request reply, then deliver inbound SSH bytes from sshd
            //    AFTER probeStartNs.
            serverState.setHoldNextGlobalRequests(1)
            let probe1 = Task { await core.probeAndDropIfDead(timeout: .milliseconds(220)) }
            try await eventually("probe global request reached server") {
                serverState.heldRequestCount == 1
            }
            try await Task.sleep(for: .milliseconds(40))
            serverState.pushSiblingLine("rekey-sibling-alive\n")
            try await eventually("sibling inbound bytes delivered during probe") {
                received.all.contains("rekey-sibling-alive")
            }
            let dropped1 = await probe1.value
            XCTAssertFalse(dropped1, "F1: inbound TCP bytes from sshd after probeStartNs must prove connection alive")
            let clientAfter1 = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfter1, "F1: healthy SSHClient must survive delayed probe reply")
            XCTAssertEqual(core.transportGeneration, 0)
            serverState.releaseHeldPromises()

            // 2) Inbound bytes arrive JUST BEFORE probeStartNs, first probe hangs with zero inbound
            //    bytes during its timeout, and the single confirmation probe succeeds.
            serverState.pushSiblingLine("pre-probe-kexinit\n")
            try await eventually("pre-probe inbound byte observed") {
                received.all.contains("pre-probe-kexinit")
            }
            let requestsBeforeConfirm = serverState.globalRequests
            serverState.setHoldNextGlobalRequests(1)
            let dropped2 = await core.probeAndDropIfDead(timeout: .milliseconds(160))
            XCTAssertFalse(dropped2, "F1: confirmation probe after recent inbound byte must keep SSHClient alive")
            XCTAssertEqual(
                serverState.globalRequests,
                requestsBeforeConfirm + 2,
                "F1: expected 1 held probe + 1 confirmation probe"
            )
            let clientAfter2 = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfter2)
            XCTAssertEqual(core.transportGeneration, 0)

            // 3) Blackholed TCP socket with ZERO inbound bytes STILL drops even after recent traffic.
            blackhole.setBlackholed(true)
            let droppedBlackhole = await core.probeAndDropIfDead(timeout: .milliseconds(150))
            XCTAssertTrue(droppedBlackhole, "F1: blackholed socket with zero inbound bytes must still drop")
            XCTAssertEqual(core.transportGeneration, 1)
        } catch {
            streamTask.cancel()
            serverState.releaseHeldPromises()
            await transport.close()
            try? await server.close()
            throw error
        }
        streamTask.cancel()
        serverState.releaseHeldPromises()
        await transport.close()
        try await server.close()

        // 4) Periodic keepalive skips redundant probes while inbound bytes arrive within interval,
        //    and still drops once the socket is blackholed and silent.
        let periodicBlackhole = BlackholeSwitch()
        let periodicState = RekeyProbeServerState()
        let periodicServer = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        BlackholeInboundHandler(state: periodicBlackhole),
                        NIOSSHHandler(
                            role: .server(SSHServerConfiguration(
                                hostKeys: [hostKey],
                                userAuthDelegate: auth,
                                globalRequestDelegate: periodicState
                            )),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: { childChannel, channelType in
                                guard channelType == .session else {
                                    return childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                                }
                                return childChannel.eventLoop.makeCompletedFuture {
                                    try childChannel.pipeline.syncOperations.addHandler(
                                        RekeySiblingExecHandler(state: periodicState)
                                    )
                                }
                            }
                        )
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let periodicPort = try XCTUnwrap(periodicServer.localAddress?.port.flatMap { UInt16(exactly: $0) })
        let periodicCreds = SSHCredentials(
            host: "127.0.0.1", port: periodicPort, username: "u", password: "p", remoteSocketPath: "")
        let periodicCore = SSHConnectionCore(
            credentials: periodicCreds,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: .milliseconds(150),
            keepaliveTimeout: .milliseconds(120))
        let periodicTransport = CitadelTransport(
            credentials: periodicCreds, connection: periodicCore, backend: .ssh(periodicCore))
        let periodicLines = EventLog()
        let periodicStream = Task {
            do {
                for try await line in periodicTransport.stream(requestLine("p", method: "events.subscribe")) {
                    periodicLines.add(line)
                }
            } catch {}
        }
        do {
            try await eventually("periodic sibling stream ready") {
                periodicLines.all.contains("ready")
            }
            let requestsBaseline = periodicState.globalRequests
            for tick in 0..<8 {
                try await Task.sleep(for: .milliseconds(45))
                periodicState.pushSiblingLine("beat-\(tick)\n")
            }
            XCTAssertEqual(
                periodicState.globalRequests,
                requestsBaseline,
                "F1: periodic keepalive must skip redundant global-request probes while inbound bytes arrive within interval"
            )
            XCTAssertEqual(periodicCore.transportGeneration, 0)

            periodicBlackhole.setBlackholed(true)
            try await eventually("periodic keepalive drops blackholed socket", timeout: 3.0) {
                periodicCore.transportGeneration == 1
            }
        } catch {
            periodicStream.cancel()
            periodicState.releaseHeldPromises()
            await periodicTransport.close()
            try? await periodicServer.close()
            throw error
        }
        periodicStream.cancel()
        periodicState.releaseHeldPromises()
        await periodicTransport.close()
        try await periodicServer.close()
    }

    private func startBridgeServer() async throws -> Channel {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let auth = KeepaliveTestAnyPassword()
        let sharedState = StallingHerdrExecHandler.makeSharedState()
        return try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: auth)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { childChannel, channelType in
                            guard channelType == .session else {
                                return childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                            }
                            return childChannel.eventLoop.makeCompletedFuture {
                                try childChannel.pipeline.syncOperations.addHandler(
                                    StallingHerdrExecHandler(shared: sharedState)
                                )
                            }
                        }
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
    }

    func testOrdinaryBridgeReadsMatchingReplyBeforeClosingSSHChannel() async throws {
        let server = try await startBridgeServer()
        let port = try XCTUnwrap(server.localAddress?.port.flatMap { UInt16(exactly: $0) })
        let credentials = SSHCredentials(
            host: "127.0.0.1", port: port, username: "u", password: "p", remoteSocketPath: "")
        let core = SSHConnectionCore(
            credentials: credentials, hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000)
        let store = RemoteBridgeHostStore()
        store.markRemoteBridge(host: credentials.host)
        let transport = CitadelTransport(credentials: credentials, connection: core,
                                         backend: .ssh(core), requestChannelSettings: testSettings(),
                                         remoteBridgeStore: store)
        do {
            let list = try await transport.roundTrip(requestLine("list", method: "agent.list"))
            XCTAssertEqual(RequestChannel.responseID(list), "list")
            XCTAssertTrue(list.contains("agent_list"))
            let ping = try await transport.roundTrip(requestLine("check", method: "ping"), onBytesReceived: { _ in })
            XCTAssertEqual(RequestChannel.responseID(ping), "check")
            XCTAssertTrue(ping.contains("pong"))
            do {
                _ = try await transport.roundTrip(requestLine("silent", method: "pane.read"))
                XCTFail("An unanswered request must not leave the reader waiting")
            } catch TransportError.requestTimedOut {}
            let after = try await transport.roundTrip(requestLine("after", method: "ping"))
            XCTAssertEqual(RequestChannel.responseID(after), "after")
        } catch {
            await transport.close()
            try? await server.close()
            throw error
        }
        await transport.close()
        try await server.close()
    }

    /// F1 end-to-end loopback SSH regression:
    /// `RequestChannel.expire` followed by a stalled bridge `probe()` on a healthy SSH server
    /// must close/reopen ONLY that lane and retain the exact same `SSHClient` (`===`).
    func testStalledBridgeExpireAndFollowUpProbeKeepsHealthySSHClientAlive() async throws {
        let server = try await startBridgeServer()
        let port = try XCTUnwrap(server.localAddress?.port.flatMap { UInt16(exactly: $0) })

        let credentials = SSHCredentials(
            host: "127.0.0.1", port: port, username: "u", password: "p", remoteSocketPath: "")
        let core = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .seconds(2))
        var settings = testSettings()
        settings.requestTimeout = 80 * ms
        settings.probeTimeout = 80 * ms
        settings.openTimeout = 2_000 * ms
        let transport = CitadelTransport(
            credentials: credentials,
            connection: core,
            backend: .ssh(core),
            requestChannelSettings: settings)

        do {
            // 1) First request triggers background capability probe (api_bridge_multi == true)
            //    and opens the first held `.interactive` RequestChannel (stalledFirstMulti).
            let warmup = try await transport.roundTrip(requestLine("warmup", method: "pane.send_text"))
            XCTAssertTrue(warmup.contains(#""ok":true"#))
            await transport.requestChannelPool.settle()
            let hasOpen = await transport.requestChannelPool.hasOpenChannel(session: nil, lane: .interactive)
            XCTAssertTrue(hasOpen, "held interactive RequestChannel should be open")
            let clientBefore = try await core.connectedClientID()

            // 2) Send a request onto the stalled first bridge -> expires at 80 ms, marks lane suspect.
            do {
                _ = try await transport.roundTrip(requestLine("stalled-1", method: "pane.send_text"))
                XCTFail("expected stalled bridge request to time out")
            } catch TransportError.requestTimedOut {}

            // 3) Next request runs RequestChannelPool.prepare -> calls probe() on the STILL-stalled
            //    first bridge -> probe() times out at 80 ms, closes ONLY lane #1, triggers async SSH
            //    probe, opens lane #2 on the SAME SSHClient, and delivers the reply!
            let recovered = try await transport.roundTrip(requestLine("after-probe", method: "pane.send_text"))
            XCTAssertTrue(recovered.contains(#""via":"multi-2""#), "expected fresh lane #2 reply, got: \(recovered)")

            // Ensure any async SSH probe triggered by expire/probe has completed.
            let dropped = await core.probeAndDropIfDead()
            XCTAssertFalse(dropped)
            let clientAfter = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfter, "F1: bridge expire + follow-up probe timeout must retain healthy SSHClient")
            XCTAssertEqual(core.transportGeneration, 0, "F1: healthy SSHClient must never be dropped")
        } catch {
            await transport.close()
            try? await server.close()
            throw error
        }
        await transport.close()
        try await server.close()
    }

    /// F2 end-to-end loopback SSH regression:
    /// A `PaneInputChannel` ACK timeout on a stalled pane with a healthy SSH server must end
    /// ONLY that `PaneInputChannel` (`.ended(.timedOut)`) and retain the exact same `SSHClient`
    /// (`===`) so sibling streams and execs are completely unaffected.
    func testStalledPaneInputAckTimeoutKeepsHealthySSHClientAlive() async throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let auth = KeepaliveTestAnyPassword()
        let sharedState = StallingHerdrExecHandler.makeSharedState()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(NIOSSHHandler(
                        role: .server(SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: auth)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { childChannel, channelType in
                            guard channelType == .session else {
                                return childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                            }
                            return childChannel.eventLoop.makeCompletedFuture {
                                try childChannel.pipeline.syncOperations.addHandler(
                                    StallingHerdrExecHandler(shared: sharedState)
                                )
                            }
                        }
                    ))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(server.localAddress?.port.flatMap { UInt16(exactly: $0) })

        let credentials = SSHCredentials(
            host: "127.0.0.1", port: port, username: "u", password: "p", remoteSocketPath: "")
        let core = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .seconds(2))
        let backend = ExecBackend.ssh(core)

        do {
            let clientBefore = try await core.connectedClientID()
            let link = try await backend.openLink(CitadelTransport.inputStreamBridgeCommand(session: nil))
            let inputChannel = PaneInputChannel(
                link: link,
                openLine: inputOpenLine,
                openTimeout: 2_000 * ms,
                ackTimeout: 100 * ms,
                closeTimeout: 500 * ms
            )
            try await inputChannel.start()

            // Send a keystroke onto the stalled pane and wait for the ACK deadline to fire.
            try inputChannel.send("x")
            var events: [PaneInputChannel.Event] = []
            for await event in inputChannel.events { events.append(event) }
            XCTAssertEqual(events, [.ended(.timedOut)])

            // Let the async SSH liveness probe triggered by noteTimedOut() finish, and confirm
            // a sibling exec still runs on the exact same SSHClient!
            let dropped = await core.probeAndDropIfDead()
            XCTAssertFalse(dropped)
            let clientAfter = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfter, "F2: pane ACK timeout must retain healthy SSHClient")
            XCTAssertEqual(core.transportGeneration, 0, "F2: healthy SSHClient must never be dropped")

            let siblingOutput = try await core.executeStdoutForTesting("echo sibling")
            XCTAssertEqual(siblingOutput, "sibling-ok\n")
            let clientAfterSibling = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterSibling, "sibling exec must run on original SSHClient")
        } catch {
            await core.close()
            try? await server.close()
            throw error
        }
        await core.close()
        try await server.close()
    }

    /// F3 live OpenSSH `sshd` verification: exercises the bare `SSH_MSG_CHANNEL_OPEN("session")`
    /// protocol liveness probe against real localhost `/usr/sbin/sshd`, confirming immediate
    /// confirmation + clean close + retained `SSHClient` + subsequent exec on the same session.
    func testSSHProtocolLivenessProbeAgainstRealLocalhostSSHD() async throws {
        let credentials = try LiveEnvironment.requireLiveCredentials()
        let core = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .seconds(5))
        do {
            let clientBefore = try await core.connectedClientID()
            // Run multiple consecutive bare session probes to verify sshd frees each
            // immediately-closed probe slot and keeps the connection healthy.
            for _ in 0..<3 {
                let dropped = await core.probeAndDropIfDead()
                XCTAssertFalse(dropped, "real OpenSSH sshd must confirm bare session open")
            }
            let clientAfter = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfter, "SSHClient must remain identical across live probes")
            XCTAssertEqual(core.transportGeneration, 0)
            // Confirm a normal exec still succeeds on the exact same SSHClient afterwards.
            let out = try await core.executeStdoutForTesting("printf alive")
            XCTAssertEqual(out, "alive")
            let clientAfterExec = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterExec)
        } catch {
            await core.close()
            throw error
        }
        await core.close()
    }

    /// Real NIOSSH server-initiated rekey regression covering BOTH P1 and P2:
    /// 1) Positive control: proves `SSHHandlerQueueCounts.inspect` detects open child channels (`1` when
    ///    a held stream is open, `0` once closed).
    /// 2) P2 (probe during real rekey, fast & slow): keepalive probe overlapping a real server-initiated
    ///    rekey (`serverSSHHandler._rekey()`) keeps the connection alive (`transportGeneration == 0`) AND
    ///    leaves ZERO pending child channels or global-request waiters on the multiplexer/handler.
    /// 3) P1 (ordinary exec, `SharedFirstLink` stream, and `CountedSharedLink` channel started during
    ///    real rekey): when Citadel's 15 s channel-open deadline fires after the rekey recovered,
    ///    `channelCreationFailed` is propagated to the caller WITHOUT dropping the recovered shared
    ///    `SSHClient` (`transportGeneration` stays `0` and sibling/subsequent execs succeed on it).
    /// 4) Negative control: a blackholed TCP socket still drops and advances `transportGeneration`.
    func testRealServerInitiatedRekeyPreservesConnectionOnProbeAndExec() async throws {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let auth = KeepaliveTestAnyPassword()
        let blackhole = BlackholeSwitch()
        let rekeyGate = RekeyGateState()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers(
                        BlackholeInboundHandler(state: blackhole),
                        RekeyGateInboundHandler(state: rekeyGate),
                        NIOSSHHandler(
                            role: .server(SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: auth)),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: { childChannel, channelType in
                                guard channelType == .session else {
                                    return childChannel.eventLoop.makeFailedFuture(FakeRejectedOpen())
                                }
                                return childChannel.eventLoop.makeCompletedFuture {
                                    try childChannel.pipeline.syncOperations.addHandler(RealRekeyEchoExecHandler())
                                }
                            }
                        )
                    )
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(server.localAddress?.port.flatMap { UInt16(exactly: $0) })

        let credentials = SSHCredentials(
            host: "127.0.0.1", port: port, username: "u", password: "p", remoteSocketPath: "")
        let core = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 10_000_000_000,
            keepaliveInterval: nil,
            keepaliveTimeout: .milliseconds(300))
        let transport = CitadelTransport(credentials: credentials, connection: core, backend: .ssh(core))

        do {
            let clientBefore = try await core.connectedClientID()
            let rawParentChannel = await core.currentParentChannelForTesting()
            let parentChannel = try XCTUnwrap(rawParentChannel)
            XCTAssertEqual(core.transportGeneration, 0)

            // 1) Positive control: verify our Mirror inspector actually counts live child channels.
            let warmup = try await core.executeStdoutForTesting("warmup")
            XCTAssertEqual(warmup, "ok:warmup\n")
            try await eventually("multiplexer idle after warmup") {
                (try? await SSHHandlerQueueCounts.inspect(on: parentChannel))?.multiplexerChannels == 0
            }

            let heldReady = EventLog()
            let heldStreamTask = Task {
                let (stdin, sink) = AsyncStream<ByteBuffer>.makeStream()
                defer { sink.finish() }
                let link = ExecBackend.ssh(core).openStreamLink("hold-stream")
                try? await link.run(stdin: stdin) { chunk in
                    if case .stdout(let bytes) = chunk {
                        heldReady.add(String(buffer: bytes))
                    }
                }
            }
            try await eventually("held stream ready") { heldReady.all.contains("stream-ready\n") }
            let duringHeld = try await SSHHandlerQueueCounts.inspect(on: parentChannel)
            XCTAssertEqual(duringHeld.multiplexerChannels, 1, "positive control: inspector must detect 1 active child channel")
            heldStreamTask.cancel()
            try await eventually("held stream closed on multiplexer") {
                (try? await SSHHandlerQueueCounts.inspect(on: parentChannel))?.multiplexerChannels == 0
            }

            // 2a) P2: Real server-initiated rekey overlapping a keepalive probe (completes within timeout).
            rekeyGate.beginHold()
            try await rekeyGate.triggerServerRekey()
            try await eventually("client KEXINIT+KEXDH_INIT held at server gate") {
                rekeyGate.heldPacketCount > 0
            }
            let probe1 = Task { await core.probeAndDropIfDead(timeout: .milliseconds(600)) }
            try await eventually("probe global request queued while client is rekeying") {
                (try? await SSHHandlerQueueCounts.inspect(on: parentChannel))?.pendingGlobalRequests == 1
            }
            let midRekeyCounts = try await SSHHandlerQueueCounts.inspect(on: parentChannel)
            XCTAssertEqual(
                midRekeyCounts.multiplexerChannels,
                0,
                "P2: keepalive probe during real rekey must NOT open/leak a child channel in SSHChannelMultiplexer"
            )
            XCTAssertEqual(
                midRekeyCounts.pendingGlobalRequests,
                1,
                "positive control: inspector must detect 1 queued global request while client is rekeying"
            )
            try await rekeyGate.release()
            let dropped1 = await probe1.value
            XCTAssertFalse(dropped1, "P2: keepalive probe overlapping real rekey must keep connection alive")
            XCTAssertEqual(core.transportGeneration, 0)
            let clientAfterRekey1 = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterRekey1)

            try await eventually("client and server queues drained to zero after rekey #1") {
                guard let clientCounts = try? await SSHHandlerQueueCounts.inspect(on: parentChannel),
                      let serverCounts = try? await rekeyGate.inspectServerSSHHandler()
                else { return false }
                return clientCounts == SSHHandlerQueueCounts(
                    multiplexerChannels: 0,
                    pendingChannelInitializations: 0,
                    pendingGlobalRequests: 0,
                    pendingGlobalRequestResponses: 0
                ) && serverCounts.multiplexerChannels == 0
            }

            // 2b) P2: Slow real server-initiated rekey exceeding first probe timeout (confirmation path).
            rekeyGate.beginHold()
            try await rekeyGate.triggerServerRekey()
            try await eventually("client KEXINIT+KEXDH_INIT held for slow rekey #2") {
                rekeyGate.heldPacketCount > 0
            }
            let probe2 = Task { await core.probeAndDropIfDead(timeout: .milliseconds(120)) }
            try await Task.sleep(for: .milliseconds(170))
            try await rekeyGate.release()
            let dropped2 = await probe2.value
            XCTAssertFalse(dropped2, "P2: slow real rekey exceeding first probe timeout must keep connection alive")
            XCTAssertEqual(core.transportGeneration, 0)
            let clientAfterRekey2 = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterRekey2)
            try await eventually("client and server queues drained to zero after slow rekey #2") {
                guard let clientCounts = try? await SSHHandlerQueueCounts.inspect(on: parentChannel),
                      let serverCounts = try? await rekeyGate.inspectServerSSHHandler()
                else { return false }
                return clientCounts == SSHHandlerQueueCounts(
                    multiplexerChannels: 0,
                    pendingChannelInitializations: 0,
                    pendingGlobalRequests: 0,
                    pendingGlobalRequestResponses: 0
                ) && serverCounts.multiplexerChannels == 0
            }

            // 3) P1: Ordinary exec + SharedFirstLink stream + CountedSharedLink channel started during
            //    a REAL server-initiated rekey. NIOSSH discards their SSH_MSG_CHANNEL_OPEN locally.
            //    After rekey finishes, a sibling exec succeeds on the original connection; when Citadel's
            //    15-second channelCreationFailed deadline fires, the errors propagate to their callers
            //    WITHOUT dropping the recovered SSH connection!
            rekeyGate.beginHold()
            try await rekeyGate.triggerServerRekey()
            try await eventually("client KEXINIT+KEXDH_INIT held for rekey #3") {
                rekeyGate.heldPacketCount > 0
            }
            let execDuringRekey = Task { () -> Error? in
                do {
                    _ = try await core.executeStdoutForTesting("exec-during-rekey")
                    return nil
                } catch {
                    return error
                }
            }
            let streamDuringRekey = Task { () -> Error? in
                do {
                    let (stdin, sink) = AsyncStream<ByteBuffer>.makeStream()
                    defer { sink.finish() }
                    let link = ExecBackend.ssh(core).openStreamLink("stream-during-rekey")
                    try await link.run(stdin: stdin) { _ in }
                    return nil
                } catch {
                    return error
                }
            }
            let countedDuringRekey = Task { () -> Error? in
                do {
                    let (stdin, sink) = AsyncStream<ByteBuffer>.makeStream()
                    defer { sink.finish() }
                    let link = try await ExecBackend.ssh(core).openLink("counted-during-rekey")
                    try await link.run(stdin: stdin) { _ in }
                    return nil
                } catch {
                    return error
                }
            }
            // Wait until all three channel opens have entered NIOSSH during `.rekeying`.
            try await eventually("all 3 channel opens registered during .rekeying") {
                ((try? await SSHHandlerQueueCounts.inspect(on: parentChannel))?.multiplexerChannels ?? 0) >= 3
            }

            // Complete the real rekey and confirm a sibling exec succeeds immediately on the original client.
            try await rekeyGate.release()
            let siblingAfterRekey = try await core.executeStdoutForTesting("sibling-after-rekey")
            XCTAssertEqual(siblingAfterRekey, "ok:sibling-after-rekey\n")
            let clientRightAfterRekey = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientRightAfterRekey)

            // Wait for Citadel's real 15 s channel-open deadlines to fire on all 3 calls.
            let execErr = await execDuringRekey.value
            let streamErr = await streamDuringRekey.value
            let countedErr = await countedDuringRekey.value
            XCTAssertEqual(execErr as? CitadelError, .channelCreationFailed, "P1: ordinary exec must still propagate channelCreationFailed")
            XCTAssertEqual(streamErr as? CitadelError, .channelCreationFailed, "P1: SharedFirstLink stream must still propagate channelCreationFailed")
            XCTAssertEqual(countedErr as? CitadelError, .channelCreationFailed, "P1: CountedSharedLink must still propagate channelCreationFailed")

            // The recovered shared SSH connection MUST still be intact!
            XCTAssertEqual(core.transportGeneration, 0, "P1: channelCreationFailed after rekey recovery must NOT drop the healthy SSH connection")
            let clientAfterDeadlines = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterDeadlines, "P1: original SSHClient must remain installed after rekey-era channelCreationFailed")
            let postDeadlineExec = try await core.executeStdoutForTesting("post-deadline")
            XCTAssertEqual(postDeadlineExec, "ok:post-deadline\n")
            let clientAfterPostExec = try await core.connectedClientID()
            XCTAssertEqual(clientBefore, clientAfterPostExec)

            // 4) Negative control: a blackholed socket STILL drops and bumps transportGeneration.
            blackhole.setBlackholed(true)
            let droppedBlackhole = await core.probeAndDropIfDead(timeout: .milliseconds(200))
            XCTAssertTrue(droppedBlackhole, "blackholed socket must still drop")
            XCTAssertEqual(core.transportGeneration, 1)
        } catch {
            try? await rekeyGate.release()
            await transport.close()
            try? await server.close()
            throw error
        }
        try? await rekeyGate.release()
        await transport.close()
        try await server.close()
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
        sync.suppressDelayedSingleTap(at: 10.0, window: 0.35)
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
                viewOnly: false
            ),
            "stale updateUIView pass must not yank focus right after terminal became first responder"
        )

        // 3) Deliberate collapse, backgrounding, or view-only still resign immediately.
        XCTAssertFalse(
            sync.shouldSuppressResign(
                now: 20.06,
                deliberateCollapse: true,
                isForeground: true,
                viewOnly: false
            )
        )
        sync.noteFocusRequested(at: 21.0)
        XCTAssertFalse(
            sync.shouldSuppressResign(
                now: 21.05,
                deliberateCollapse: false,
                isForeground: false,
                viewOnly: false
            )
        )
        // Grace expires cleanly after pendingFocusGrace.
        sync.noteFocusRequested(at: 22.0)
        XCTAssertFalse(
            sync.shouldSuppressResign(
                now: 22.60,
                deliberateCollapse: false,
                isForeground: true,
                viewOnly: false
            )
        )
    }
}
