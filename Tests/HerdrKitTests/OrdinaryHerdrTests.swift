import XCTest
import Foundation
import Citadel
import NIOCore
@testable import HerdrKit

/// Tests ordinary `herdrdev/herdr` v0.9.5 support using recorded real v0.9.5 answers
/// (with invented names, paths, and IDs) from `Fixtures/ordinary-herdr-v095.json`.
final class OrdinaryHerdrTests: XCTestCase {

    private struct V095Fixtures: Decodable {
        let apiBridgeStderr: String
        let apiBridgeExitCode: Int
        let remoteBridgeDaemonDownStderr: String
        let remoteBridgeDaemonDownExitCode: Int
        let ping: String
        let pingAfterForkUpdate: String
        let agentList: String
        let paneList: String
        let paneRead: String
        let paneSendText: String
        let paneStreamError: String
        let gramListError: String
        let agentTranscriptError: String
        let serverUpdateCheckError: String

        enum CodingKeys: String, CodingKey {
            case apiBridgeStderr = "api_bridge_stderr"
            case apiBridgeExitCode = "api_bridge_exit_code"
            case remoteBridgeDaemonDownStderr = "remote_bridge_daemon_down_stderr"
            case remoteBridgeDaemonDownExitCode = "remote_bridge_daemon_down_exit_code"
            case ping
            case pingAfterForkUpdate = "ping_after_fork_update"
            case agentList = "agent_list"
            case paneList = "pane_list"
            case paneRead = "pane_read"
            case paneSendText = "pane_send_text"
            case paneStreamError = "pane_stream_error"
            case gramListError = "gram_list_error"
            case agentTranscriptError = "agent_transcript_error"
            case serverUpdateCheckError = "server_update_check_error"
        }
    }

    private func loadFixtures() throws -> V095Fixtures {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let url = dir.appendingPathComponent("Fixtures/ordinary-herdr-v095.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(V095Fixtures.self, from: data)
    }

    // MARK: - Failure classification

    func testClassifyBridgeFailureRecognizesRealV095UnknownCommandWithoutFalsePositives() throws {
        let fixtures = try loadFixtures()
        let classified = CitadelTransport.classifyBridgeFailure(
            stderr: fixtures.apiBridgeStderr,
            exitCode: fixtures.apiBridgeExitCode,
            host: "workstation.example"
        )
        guard case .herdrIncompatible(let host) = classified else {
            return XCTFail("expected .herdrIncompatible, got \(classified)")
        }
        XCTAssertEqual(host, "workstation.example")

        // Wrong exit code must not be misclassified as missing api-bridge.
        let wrongExit = CitadelTransport.classifyBridgeFailure(
            stderr: fixtures.apiBridgeStderr, exitCode: 1, host: "workstation.example"
        )
        guard case .bridgeFailed = wrongExit else {
            return XCTFail("exit 1 must stay .bridgeFailed, got \(wrongExit)")
        }

        // Unrelated exit 2 usage error must not be misclassified as missing api-bridge.
        let otherExit2 = CitadelTransport.classifyBridgeFailure(
            stderr: "unknown command: bogus\n", exitCode: 2, host: "workstation.example"
        )
        guard case .bridgeFailed = otherExit2 else {
            return XCTFail("unrelated exit 2 must stay .bridgeFailed, got \(otherExit2)")
        }
    }

    func testClassifyBridgeFailureRecognizesRemoteBridgeDaemonDown() throws {
        let fixtures = try loadFixtures()
        let classified = CitadelTransport.classifyBridgeFailure(
            stderr: fixtures.remoteBridgeDaemonDownStderr,
            exitCode: fixtures.remoteBridgeDaemonDownExitCode,
            host: "workstation.example"
        )
        guard case .daemonUnavailable(let host) = classified else {
            return XCTFail("expected .daemonUnavailable, got \(classified)")
        }
        XCTAssertEqual(host, "workstation.example")
    }

    // MARK: - CitadelTransport fallback, per-host memory, and automatic recovery

    private struct FakeExitError: RemoteExitError {
        let remoteExitCode: Int
    }

    private struct OneShotRemoteLink: RequestChannelLink {
        let onRequest: @Sendable (String) -> String

        func run(
            stdin: AsyncStream<ByteBuffer>,
            onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
        ) async throws {
            var input = ""
            for await chunk in stdin {
                input += String(buffer: chunk)
            }
            let firstLine = input.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            let reply = onRequest(firstLine)
            await onOutput(.stdout(ByteBuffer(string: reply + "\n")))
        }
    }

    private final class FakeOrdinaryHostBackend: @unchecked Sendable {
        private let lock = NSLock()
        private let fixtures: V095Fixtures
        private var upgradedToFork = false
        private var apiBridgeCalls = 0
        private var remoteBridgeCalls = 0

        init(fixtures: V095Fixtures, upgradedToFork: Bool = false) {
            self.fixtures = fixtures
            self.upgradedToFork = upgradedToFork
        }

        var apiBridgeCount: Int { lock.withLock { apiBridgeCalls } }
        var remoteBridgeCount: Int { lock.withLock { remoteBridgeCalls } }

        func upgradeToFork() { lock.withLock { upgradedToFork = true } }

        private func answer(_ requestLine: String) -> String {
            let upgraded = lock.withLock { upgradedToFork }
            let obj = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
            let id = obj["id"] as? String ?? "1"
            let method = obj["method"] as? String ?? ""
            let raw: String
            switch method {
            case "ping":
                raw = upgraded ? fixtures.pingAfterForkUpdate : fixtures.ping
            case "agent.list":
                raw = fixtures.agentList
            case "pane.list":
                raw = fixtures.paneList
            case "pane.read":
                raw = fixtures.paneRead
            case "pane.send_text":
                raw = fixtures.paneSendText
            case "pane.stream":
                raw = fixtures.paneStreamError
            case "gram.list":
                raw = fixtures.gramListError
            case "agent.transcript":
                raw = fixtures.agentTranscriptError
            case "server.update_check":
                raw = fixtures.serverUpdateCheckError
            default:
                raw = fixtures.gramListError
            }
            return Self.replaceID(in: raw, with: id)
        }

        private static func replaceID(in json: String, with id: String) -> String {
            guard var obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
                return json
            }
            obj["id"] = id
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return json }
            return String(decoding: data, as: UTF8.self)
        }

        var backend: ExecBackend {
            ExecBackend(
                execute: { command in
                    let req = ScriptedHost.request(in: command)
                    let isChannelProbe = req.contains("herdrkit:request-channel-probe:")
                    let upgraded = self.lock.withLock {
                        if !isChannelProbe {
                            self.apiBridgeCalls += 1
                        }
                        return self.upgradedToFork
                    }
                    return AsyncThrowingStream { continuation in
                        if !upgraded {
                            continuation.yield(.stderr(ByteBuffer(string: self.fixtures.apiBridgeStderr)))
                            continuation.finish(throwing: FakeExitError(remoteExitCode: self.fixtures.apiBridgeExitCode))
                            return
                        }
                        let reply = self.answer(req)
                        continuation.yield(.stdout(ByteBuffer(string: reply + "\n")))
                        continuation.finish()
                    }
                },
                openLink: { _ in
                    throw FakeExitError(remoteExitCode: 2)
                },
                openStreamLink: { command in
                    if command.contains("remote-api-bridge") {
                        self.lock.withLock { self.remoteBridgeCalls += 1 }
                        return OneShotRemoteLink { req in self.answer(req) }
                    }
                    // api-bridge stream fails with exit 2 on ordinary herdr.
                    return OneShotRemoteLink { _ in "" }
                }
            )
        }
    }

    private func makeTransport(
        hostName: String,
        backend: ExecBackend,
        store: RemoteBridgeHostStore
    ) -> CitadelTransport {
        let credentials = SSHCredentials(host: hostName, username: "alex", password: "pw", remoteSocketPath: "")
        let connection = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 1_000_000_000
        )
        return CitadelTransport(
            credentials: credentials,
            connection: connection,
            backend: backend,
            remoteBridgeStore: store
        )
    }

    func testOrdinaryHostFallsBackRemembersPerHostAndReturnsAfterUpgrade() async throws {
        let fixtures = try loadFixtures()
        let store = RemoteBridgeHostStore(defaults: nil)
        let host = FakeOrdinaryHostBackend(fixtures: fixtures)
        let transport = makeTransport(hostName: "workstation.example", backend: host.backend, store: store)

        // 1. First call tries api-bridge once, recognizes v0.9.5 exit 2, falls back to remote-api-bridge.
        let agentsReply = try await transport.roundTrip(#"{"id":"req-1","method":"agent.list","params":{}}"#)
        XCTAssertTrue(agentsReply.contains("notes-helper"), agentsReply)
        XCTAssertEqual(host.apiBridgeCount, 1)
        XCTAssertEqual(host.remoteBridgeCount, 1)
        XCTAssertTrue(store.usesRemoteBridge(host: "workstation.example"))

        // 2. Subsequent calls go straight to remote-api-bridge (zero extra api-bridge attempts).
        let readReply = try await transport.roundTrip(#"{"id":"req-2","method":"pane.read","params":{"pane_id":"w1:p1","source":"recent","format":"ansi"}}"#)
        XCTAssertTrue(readReply.contains("hello_ordinary"), readReply)
        XCTAssertEqual(host.apiBridgeCount, 1)
        XCTAssertEqual(host.remoteBridgeCount, 2)

        // 3. A fresh transport on the same host remembers remote-api-bridge immediately.
        let reconnected = makeTransport(hostName: "workstation.example", backend: host.backend, store: store)
        _ = try await reconnected.roundTrip(#"{"id":"req-3","method":"ping","params":{}}"#)
        XCTAssertEqual(host.apiBridgeCount, 1, "remembered host must not retry api-bridge before upgrade")
        XCTAssertEqual(host.remoteBridgeCount, 3)
        XCTAssertTrue(store.usesRemoteBridge(host: "workstation.example"))

        // 4. Host updates to our fork: the next ping advertises fork capabilities and
        //    automatically clears remote-api-bridge so subsequent calls return to api-bridge.
        host.upgradeToFork()
        _ = try await reconnected.roundTrip(#"{"id":"req-4","method":"ping","params":{}}"#)
        XCTAssertFalse(store.usesRemoteBridge(host: "workstation.example"),
                       "fork ping must clear remembered remote-api-bridge")

        _ = try await reconnected.roundTrip(#"{"id":"req-5","method":"agent.list","params":{}}"#)
        XCTAssertEqual(host.apiBridgeCount, 2, "upgraded host must return to api-bridge automatically")
        XCTAssertEqual(host.remoteBridgeCount, 4)
    }

    func testForkHostUsesApiBridgeWithZeroExtraRoundTrips() async throws {
        let fixtures = try loadFixtures()
        let store = RemoteBridgeHostStore(defaults: nil)
        let host = FakeOrdinaryHostBackend(fixtures: fixtures, upgradedToFork: true)
        let transport = makeTransport(hostName: "forkbox.example", backend: host.backend, store: store)

        let reply = try await transport.roundTrip(#"{"id":"req-1","method":"agent.list","params":{}}"#)
        XCTAssertTrue(reply.contains("notes-helper"))
        XCTAssertEqual(host.apiBridgeCount, 1)
        XCTAssertEqual(host.remoteBridgeCount, 0)
        XCTAssertFalse(store.usesRemoteBridge(host: "forkbox.example"))
    }

    // MARK: - HerdrClient + Ordinary v0.9.5 wire fixtures

    func testHerdrClientWorksAgainstOrdinaryV095Fixtures() async throws {
        let fixtures = try loadFixtures()
        let store = RemoteBridgeHostStore(defaults: nil)
        let host = FakeOrdinaryHostBackend(fixtures: fixtures)
        let transport = makeTransport(hostName: "workstation.example", backend: host.backend, store: store)
        let client = HerdrClient(transport: transport)

        let pong = try await client.serverVersionAndCapabilities()
        XCTAssertEqual(pong.version, "0.9.5")
        XCTAssertEqual(pong.capabilities?.liveHandoff, true)
        XCTAssertEqual(pong.capabilities?.indicatesFork, false)
        XCTAssertEqual(pong.capabilities?.agentTranscript, false)
        XCTAssertEqual(pong.capabilities?.serverUpdate, false)

        let probe = await client.probeFork()
        XCTAssertEqual(probe, .notFork)

        let agents = try await client.agentList()
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents[0].paneID, "w1:p1")
        XCTAssertEqual(agents[0].name, "notes-helper")

        let read = try await client.paneRead(pane: "w1:p1", source: .recent, format: .ansi)
        XCTAssertEqual(read.paneID, "w1:p1")
        XCTAssertEqual(read.text, "echo hello_ordinary\nhello_ordinary")

        // ServerUpdateCard hides the tooOld card & badge for ordinary herdr, while
        // preserving .tooOld for older forks (ordinaryHerdr: false).
        let ordinaryCard = ServerUpdateCard.make(
            capabilities: pong.capabilities,
            capabilitiesKnown: true,
            check: .unknown,
            flow: .idle,
            pendingRestart: nil,
            missingBefore: [],
            ordinaryHerdr: true
        )
        XCTAssertEqual(ordinaryCard, .hidden)

        let oldForkCard = ServerUpdateCard.make(
            capabilities: pong.capabilities,
            capabilitiesKnown: true,
            check: .unknown,
            flow: .idle,
            pendingRestart: nil,
            missingBefore: [],
            ordinaryHerdr: false
        )
        XCTAssertEqual(oldForkCard, .tooOld)
    }

    func testPaneStreamUnsupportedMatcher() throws {
        let fixtures = try loadFixtures()
        let envelope = try JSONDecoder().decode(ErrorEnvelope.self, from: Data(fixtures.paneStreamError.utf8))
        XCTAssertTrue(isPaneStreamUnsupported(envelope.error))

        let paneNotFound = APIError(code: "pane_not_found", message: "pane w1:p9 not found")
        XCTAssertFalse(isPaneStreamUnsupported(paneNotFound))

        let otherMethod = APIError(code: "invalid_request", message: "invalid request: unknown variant `gram.list`")
        XCTAssertFalse(isPaneStreamUnsupported(otherMethod))

        XCTAssertFalse(isPaneStreamUnsupported(TransportError.closedBeforeResponse))
    }

    // MARK: - Calm polling schedule and terminal normalization

    func testPanePollScheduleSlowsWhenIdleAndWakesOnInput() {
        var schedule = PanePollSchedule()
        XCTAssertEqual(schedule.nextAfterRead(changed: true), .milliseconds(1000))
        XCTAssertEqual(schedule.nextAfterRead(changed: false), .milliseconds(1500))
        XCTAssertEqual(schedule.nextAfterRead(changed: false), .milliseconds(2500))
        XCTAssertEqual(schedule.nextAfterRead(changed: false), .milliseconds(4000))
        XCTAssertEqual(schedule.nextAfterRead(changed: false), .milliseconds(4000))

        // Output change resets back to active rate.
        XCTAssertEqual(schedule.nextAfterRead(changed: true), .milliseconds(1000))
        XCTAssertEqual(schedule.nextAfterRead(changed: false), .milliseconds(1500))

        // Typing wakes up promptly and resets idle counter.
        XCTAssertEqual(schedule.noteInput(), .milliseconds(300))
        XCTAssertEqual(schedule.unchangedCount, 0)

        // Error backs off exponentially and resets on next read.
        let err1 = schedule.nextAfterError()
        let err2 = schedule.nextAfterError()
        XCTAssertGreaterThan(err2, err1)
        XCTAssertEqual(schedule.nextAfterRead(changed: false), .milliseconds(1500))
    }

    func testNormalizePaneReadConvertsBareLFWithoutDoublingCRLF() {
        XCTAssertEqual(
            String(decoding: normalizePaneReadForTerminal("line1\nline2\r\nline3"), as: UTF8.self),
            "line1\r\nline2\r\nline3"
        )
    }
}
