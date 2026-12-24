import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HerdrKit

final class McpConnectTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AccountServiceStub.reset()
    }

    override func tearDown() {
        AccountServiceStub.reset()
        super.tearDown()
    }

    // MARK: - Model tests (desktop `test/mcpConnect.test.ts` vectors)

    func testModelValidatesCodesApprovalReadinessSelectionsAndFormatting() {
        XCTAssertEqual(McpConnectModel.normalizeHumanCode("abcd-2345"), "ABCD2345")
        XCTAssertTrue(McpConnectModel.isCompleteHumanCode("abcd 2345"))
        XCTAssertFalse(McpConnectModel.isCompleteHumanCode("ABCD-234"))
        // 0, 1, I, O excluded from alphabet
        XCTAssertFalse(McpConnectModel.isCompleteHumanCode("ABCD-01IO"))

        XCTAssertTrue(McpConnectModel.canApprove(code: "ABCD-2345", label: "Claude", selectedCount: 1, busy: false, ended: false))
        XCTAssertFalse(McpConnectModel.canApprove(code: "ABCD-2345", label: "Claude", selectedCount: 0, busy: false, ended: false))
        XCTAssertFalse(McpConnectModel.canApprove(code: "ABCD", label: "Claude", selectedCount: 1, busy: false, ended: false))
        XCTAssertFalse(McpConnectModel.canApprove(code: "ABCD-2345", label: "  ", selectedCount: 1, busy: false, ended: false))
        XCTAssertFalse(McpConnectModel.canApprove(code: "ABCD-2345", label: "Claude", selectedCount: 1, busy: true, ended: false))
        XCTAssertFalse(McpConnectModel.canApprove(code: "ABCD-2345", label: "Claude", selectedCount: 1, busy: false, ended: true))

        XCTAssertEqual(McpConnectModel.wrongCodeMessage(attemptsLeft: 3), "Wrong code. 3 attempts left.")
        XCTAssertEqual(McpConnectModel.wrongCodeMessage(attemptsLeft: 1), "Wrong code. 1 attempt left.")
        XCTAssertEqual(
            McpConnectModel.wrongCodeMessage(attemptsLeft: 0),
            "Too many wrong codes. This connection request was denied."
        )

        let machines: [McpConnectMachineAgents] = [
            McpConnectMachineAgents(
                machineID: "m1",
                machineLabel: "Work Mac",
                agents: [
                    McpConnectAgent(terminalID: "t1", name: "Builder"),
                    McpConnectAgent(terminalID: "t2", name: "Reviewer"),
                ]
            ),
            McpConnectMachineAgents(
                machineID: "m2",
                machineLabel: "Linux Box",
                agents: [McpConnectAgent(terminalID: "t3", name: "Deploy")]
            ),
        ]
        let chosen: Set<String> = [
            McpConnectModel.agentSelectionKey(machineID: "m1", terminalID: "t2"),
            McpConnectModel.agentSelectionKey(machineID: "m2", terminalID: "t3"),
        ]
        XCTAssertEqual(McpConnectModel.selectionPayload(machines: machines, selected: chosen), [
            McpConnectSelection(machineID: "m1", agents: ["t2"]),
            McpConnectSelection(machineID: "m2", agents: ["t3"]),
        ])

        XCTAssertEqual(
            McpConnectModel.formatConnectionMachines([
                McpConnectionMachine(hostID: "h1", machineLabel: "Work Mac", grantID: "g1", agentCount: 1)
            ]),
            "Work Mac · 1 agent"
        )
        XCTAssertEqual(
            McpConnectModel.formatConnectionMachines([
                McpConnectionMachine(hostID: "h1", machineLabel: "Work Mac", grantID: "g1", agentCount: 2),
                McpConnectionMachine(hostID: "h2", machineLabel: "Linux", grantID: "g2", agentCount: 1),
            ]),
            "2 machines · 3 agents"
        )
        XCTAssertEqual(McpConnectModel.formatConnectionMachines([]), "No machines")

        let now: Int64 = 1_700_000_000_000
        XCTAssertEqual(McpConnectModel.formatRelativeTime(timestampMs: 0, nowMs: now), "Never")
        XCTAssertEqual(McpConnectModel.formatRelativeTime(timestampMs: now - 20_000, nowMs: now), "Just now")
        XCTAssertEqual(McpConnectModel.formatRelativeTime(timestampMs: now - 5 * 60_000, nowMs: now), "5m ago")
        XCTAssertEqual(McpConnectModel.formatRelativeTime(timestampMs: now - 3 * 3_600_000, nowMs: now), "3h ago")
        XCTAssertEqual(McpConnectModel.formatRelativeTime(timestampMs: now - 2 * 86_400_000, nowMs: now), "2d ago")

        XCTAssertEqual(McpConnectModel.formatEndReason("revoked_by_client"), "Revoked by app")
        XCTAssertEqual(McpConnectModel.formatEndReason("refresh_reused"), "Ended (token reused)")
        XCTAssertEqual(McpConnectModel.formatEndReason("idle"), "Expired (inactive)")
        XCTAssertEqual(McpConnectModel.formatEndReason("redemption_failed"), "Failed to connect")
        XCTAssertEqual(McpConnectModel.formatEndReason("expired_unredeemed"), "Expired before connecting")
        XCTAssertEqual(McpConnectModel.formatEndReason("too_many_connections"), "Connection limit reached")
        XCTAssertEqual(McpConnectModel.formatEndReason(nil), "Ended")

        let sorted = McpConnectModel.sortConnections([
            McpConnection(cid: "ended-new", label: "Old", clientName: "Claude", machines: [], createdMs: 1, lastUsedMs: 10, endedMs: 500),
            McpConnection(cid: "active-old", label: "Active 1", clientName: "Claude", machines: [], createdMs: 1, lastUsedMs: 100),
            McpConnection(cid: "active-new", label: "Active 2", clientName: "ChatGPT", machines: [], createdMs: 1, lastUsedMs: 200),
        ])
        XCTAssertEqual(sorted.map(\.cid), ["active-new", "active-old", "ended-new"])

        let filtered = McpConnectModel.filterMachines(machines, query: "rev")
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].agents.map(\.terminalID), ["t2"])
    }

    // MARK: - Deep link & gateway allowlist (desktop `TestMCPConnectAllowlist` vectors)

    func testDeepLinkParsingAndGatewayAllowlist() {
        let good = "herdrup://mcp-connect?gateway=https%3A%2F%2Fmcp.herdrup.app&request=req_abc-123"
        XCTAssertEqual(
            McpConnectModel.parseLink(good),
            .valid(McpConnectLink(gateway: "https://mcp.herdrup.app", requestID: "req_abc-123"))
        )

        let winGood = "herdrup://mcp-connect/?gateway=https%3A%2F%2Fmcp.herdrup.app%2F&request=req_abc-123"
        XCTAssertEqual(
            McpConnectModel.parseLink(winGood),
            .valid(McpConnectLink(gateway: "https://mcp.herdrup.app", requestID: "req_abc-123"))
        )

        XCTAssertEqual(McpConnectModel.parseLink("herdrup://pair#abc"), .notMcpLink)
        XCTAssertEqual(McpConnectModel.parseLink("herdrup://agent/pane-1"), .notMcpLink)

        let badGateways = [
            "http://mcp.herdrup.app",
            "https://evil.example",
            "https://mcp.herdrup.app.evil.com",
            "https://mcp.herdrup.app:8443",
            "https://mcp.herdrup.app/extra",
            "https://user@mcp.herdrup.app",
            "",
        ]
        for gw in badGateways {
            XCTAssertNil(McpConnectModel.validateGateway(gw), "gateway \(gw) must be rejected")
            let encoded = gw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? gw
            let url = "herdrup://mcp-connect?gateway=\(encoded)&request=req1"
            guard case .invalid = McpConnectModel.parseLink(url) else {
                XCTFail("expected invalid link for gateway \(gw)")
                continue
            }
        }
    }

    // MARK: - Coordinator & Gateway integration tests (desktop `desk_mcp_connect_test.go` vectors)

    private func makeGatewaySession() -> (AccountSession, McpGatewayClient, StubAuthority) {
        let authority = StubAuthority(signedIn: true)
        let session = makeStubSession()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AccountServiceStub.self]
        let gwClient = McpGatewayClient(
            baseURLOverride: URL(string: "https://mcp.test")!,
            urlSession: URLSession(configuration: config)
        )
        return (session, gwClient, authority)
    }

    private func testNodePub(_ seed: UInt8) -> String {
        let bytes = (0..<32).map { seed &+ UInt8($0) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func testApproveHappyPathWrongCodeAnd409Rollback() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        let tr1 = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app/")
        let tr2 = FakeMcpTransport(mcpGrants: true, hostID: "host-2", nodePub: testNodePub(2), relayURL: "https://guest.herdrup.app")

        let machines = [
            McpConnectMachine(id: "m1", label: "Work Mac") { McpMachineLink(client: HerdrClient(transport: tr1), close: {}) },
            McpConnectMachine(id: "m2", label: "Linux Box") { McpMachineLink(client: HerdrClient(transport: tr2), close: {}) },
        ]
        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)

        final class ModeBox: @unchecked Sendable { var mode = "ok" }
        let modeBox = ModeBox()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            if req.path == "/v1/mcp/requests/req-1/approve" {
                switch modeBox.mode {
                case "ok": return .json(200, ["ok": true])
                case "wrong_code": return .json(403, ["error": "wrong_code", "attempts_left": 3])
                case "conflict": return .json(409, ["error": "not_pending"])
                default: return .error(500, "boom")
                }
            }
            return .error(404, "not_found")
        }

        // Happy path
        let ok = try await coordinator.approve(
            gateway: "https://mcp.herdrup.app",
            requestID: "req-1",
            code: "ABCD2345",
            label: "Claude Desktop",
            devicePub: testNodePub(99),
            selections: [
                McpConnectSelection(machineID: "m1", agents: ["term-1", "term-2"]),
                McpConnectSelection(machineID: "m2", agents: ["term-9"]),
            ],
            machines: machines,
            session: session
        )
        XCTAssertTrue(ok.approved)
        XCTAssertEqual(tr1.revokedGrantIDs, [])
        XCTAssertEqual(tr2.revokedGrantIDs, [])

        // Wrong code revokes created grants
        modeBox.mode = "wrong_code"
        let wrong = try await coordinator.approve(
            gateway: "https://mcp.herdrup.app",
            requestID: "req-1",
            code: "XXXXYYYY",
            label: "Claude",
            devicePub: testNodePub(99),
            selections: [McpConnectSelection(machineID: "m1", agents: ["term-1"])],
            machines: machines,
            session: session
        )
        XCTAssertFalse(wrong.approved)
        XCTAssertTrue(wrong.wrongCode)
        XCTAssertEqual(wrong.attemptsLeft, 3)
        XCTAssertEqual(tr1.revokedGrantIDs.count, 1)

        // 409 not_pending revokes created grants
        modeBox.mode = "conflict"
        let conflict = try await coordinator.approve(
            gateway: "https://mcp.herdrup.app",
            requestID: "req-1",
            code: "ABCD2345",
            label: "Claude",
            devicePub: testNodePub(99),
            selections: [McpConnectSelection(machineID: "m1", agents: ["term-1"])],
            machines: machines,
            session: session
        )
        XCTAssertFalse(conflict.approved)
        XCTAssertTrue(conflict.notPending)
        XCTAssertEqual(tr1.revokedGrantIDs.count, 2)
    }

    func testRevokeCallsGrantRevokeBeforeDeleteAndSkipsDeleteWhenUnreachable() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        let tr1 = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app")
        tr1.seedActiveGrant("grant-1")
        let tr2 = FakeMcpTransport(mcpGrants: true, hostID: "host-2", nodePub: testNodePub(2), relayURL: "https://guest.herdrup.app")
        tr2.seedActiveGrant("grant-2")

        final class ReachBox: @unchecked Sendable {
            var m2Reachable = false
            var deleteCalls = 0
        }
        let state = ReachBox()

        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            if req.method == "DELETE" && req.path == "/v1/mcp/connections/cid-retry" {
                state.deleteCalls += 1
                return .json(200, ["ok": true])
            }
            return .error(404, "not_found")
        }

        let machines = [
            McpConnectMachine(id: "m1", label: "Work Mac") { McpMachineLink(client: HerdrClient(transport: tr1), close: {}) },
            McpConnectMachine(id: "m2", label: "Linux Box") {
                guard state.m2Reachable else { throw URLError(.cannotConnectToHost) }
                return McpMachineLink(client: HerdrClient(transport: tr2), close: {})
            },
        ]
        let connMachines = [
            McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 1),
            McpConnectionMachine(hostID: "host-2", machineLabel: "Linux Box", grantID: "grant-2", agentCount: 1),
        ]
        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)

        // Attempt 1: m2 unreachable -> error names Linux Box, 0 DELETE calls.
        do {
            try await coordinator.revokeConnection(
                cid: "cid-retry",
                connectionMachines: connMachines,
                savedMachines: machines,
                session: session
            )
            XCTFail("expected revoke failure when Linux Box unreachable")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Linux Box"), error.localizedDescription)
        }
        XCTAssertEqual(state.deleteCalls, 0)

        // Attempt 2: m2 reachable -> m1 already revoked (mcp_grant_not_found), m2 revokes grant-2, DELETE sent.
        state.m2Reachable = true
        try await coordinator.revokeConnection(
            cid: "cid-retry",
            connectionMachines: connMachines,
            savedMachines: machines,
            session: session
        )
        XCTAssertEqual(state.deleteCalls, 1)
        XCTAssertEqual(tr2.revokedGrantIDs, ["grant-2"])
    }

    func testListAgentsFiltersCapabilityAnd401RefreshesToken() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        let trCap = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-1",
            nodePub: testNodePub(1),
            relayURL: "https://guest.herdrup.app",
            agents: [["pane_id": "p1", "terminal_id": "t1", "name": "Builder", "agent": "omp"]]
        )
        let trOld = FakeMcpTransport(
            mcpGrants: false,
            hostID: "host-2",
            nodePub: testNodePub(2),
            relayURL: "https://guest.herdrup.app",
            agents: [["pane_id": "p2", "terminal_id": "t2", "name": "Legacy", "agent": "omp"]]
        )
        let machines = [
            McpConnectMachine(id: "m1", label: "Capable") { McpMachineLink(client: HerdrClient(transport: trCap), close: {}) },
            McpConnectMachine(id: "m2", label: "Old") { McpMachineLink(client: HerdrClient(transport: trOld), close: {}) },
        ]
        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)
        let listed = await coordinator.listAgents(machines: machines)
        XCTAssertEqual(listed.count, 1)
        XCTAssertEqual(listed[0].machineLabel, "Capable")
        XCTAssertEqual(listed[0].agents.map(\.terminalID), ["t1"])

        // 401 triggers single-flight refresh and retry on GET /v1/mcp/connections
        final class Counter: @unchecked Sendable { var attempts = 0 }
        let counter = Counter()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            if req.path == "/v1/mcp/connections" {
                counter.attempts += 1
                if counter.attempts == 1 {
                    return .error(401, "invalid_token")
                }
                return AccountServiceStub.Reply(
                    status: 200,
                    body: #"[{"cid":"c1","label":"Claude","client_name":"Claude","machines":[],"created_ms":1,"last_used_ms":2}]"#
                )
            }
            return .error(404, "not_found")
        }
        let conns = try await gwClient.listConnections(session: session)
        XCTAssertEqual(conns.map(\.cid), ["c1"])
        XCTAssertEqual(counter.attempts, 2)
    }

    func testLoadAndUpdateGrantAgents() async throws {
        let tr = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-1",
            nodePub: testNodePub(1),
            relayURL: "https://guest.herdrup.app",
            agents: [
                ["pane_id": "p1", "terminal_id": "t1", "name": "Builder", "agent": "omp"],
                ["pane_id": "p2", "terminal_id": "t2", "name": "Reviewer", "agent": "claude"],
            ]
        )
        tr.seedActiveGrant("grant-1", agents: ["t1"])
        let machines = [
            McpConnectMachine(id: "m1", label: "Work Mac") { McpMachineLink(client: HerdrClient(transport: tr), close: {}) }
        ]
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        let states = await coordinator.loadGrantEditState(
            connectionMachines: [
                McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 1)
            ],
            savedMachines: machines
        )
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states[0].grantedTerminalIDs, ["t1"])
        XCTAssertEqual(states[0].agents.map(\.terminalID), ["t1", "t2"])

        let updated = try await coordinator.updateGrantTargets(
            grantID: "grant-1",
            machineID: "m1",
            targets: [McpAgentTarget(terminalID: "t1"), McpAgentTarget(terminalID: "t2")],
            savedMachines: machines
        )
        XCTAssertEqual(updated.agents.map(\.terminalID), ["t1", "t2"])
    }

    func testMergedGrantTargetsAndUpdatePreserveSessionPins() async throws {
        // Pure merge preserves single/multi pins on unchanged terminals and adds bare new terminals.
        let merged = McpConnectModel.mergedGrantTargets(
            existing: [
                McpAgentTarget(terminalID: "t1", agentSession: "sess-1"),
                McpAgentTarget(terminalID: "t1", agentSession: "sess-2"),
                McpAgentTarget(terminalID: "t2", agentSession: nil),
            ],
            selectedTerminalIDs: ["t1", "t2", "t3"]
        )
        XCTAssertEqual(merged, [
            McpAgentTarget(terminalID: "t1", agentSession: "sess-1"),
            McpAgentTarget(terminalID: "t1", agentSession: "sess-2"),
            McpAgentTarget(terminalID: "t2", agentSession: nil),
            McpAgentTarget(terminalID: "t3", agentSession: nil),
        ])

        // End-to-end loadGrantEditState -> mergedGrantTargets -> updateGrantTargets preserves pins on wire.
        let tr = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-1",
            nodePub: testNodePub(1),
            relayURL: "https://guest.herdrup.app",
            agents: [
                ["pane_id": "p1", "terminal_id": "t1", "name": "Pinned", "agent": "omp"],
                ["pane_id": "p2", "terminal_id": "t2", "name": "Unpinned", "agent": "claude"],
                ["pane_id": "p3", "terminal_id": "t3", "name": "Added", "agent": "codex"],
            ]
        )
        tr.seedActiveGrantTargets("grant-pin", targets: [
            McpAgentTarget(terminalID: "t1", agentSession: "sess-abc"),
            McpAgentTarget(terminalID: "t2", agentSession: nil),
        ])
        let machines = [
            McpConnectMachine(id: "m1", label: "Work Mac") { McpMachineLink(client: HerdrClient(transport: tr), close: {}) }
        ]
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        let states = await coordinator.loadGrantEditState(
            connectionMachines: [
                McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-pin", agentCount: 2)
            ],
            savedMachines: machines
        )
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states[0].grantedTargets, [
            McpAgentTarget(terminalID: "t1", agentSession: "sess-abc"),
            McpAgentTarget(terminalID: "t2", agentSession: nil),
        ])

        let targets = McpConnectModel.mergedGrantTargets(
            existing: states[0].grantedTargets,
            selectedTerminalIDs: ["t1", "t2", "t3"]
        )
        let updated = try await coordinator.updateGrantTargets(
            grantID: "grant-pin",
            machineID: "m1",
            targets: targets,
            savedMachines: machines
        )
        XCTAssertEqual(updated.agents, [
            McpAgentTarget(terminalID: "t1", agentSession: "sess-abc"),
            McpAgentTarget(terminalID: "t2", agentSession: nil),
            McpAgentTarget(terminalID: "t3", agentSession: nil),
        ])
    }

    func testCachedOwnerMissingGrantIsRevokedEvenWhenAnotherMachineIsOffline() async {
        let tr1 = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-1",
            nodePub: testNodePub(1),
            relayURL: "https://guest.herdrup.app",
            agents: [["pane_id": "p1", "terminal_id": "t1", "name": "Builder", "agent": "omp"]]
        )
        tr1.seedActiveGrant("grant-1", agents: ["t1"])

        let m1 = McpConnectMachine(id: "m1", label: "Work Mac") {
            McpMachineLink(client: HerdrClient(transport: tr1), close: {})
        }
        let m2 = McpConnectMachine(id: "m2", label: "Offline Box") {
            throw McpGatewayError.unreachable("ssh dial timeout")
        }
        let coordinator = McpConnectCoordinator(machineTimeout: 5)

        // First load caches host-1 -> m1.
        let first = await coordinator.loadGrantEditState(
            connectionMachines: [
                McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 1)
            ],
            savedMachines: [m1, m2]
        )
        XCTAssertNil(first[0].error)

        // Grant disappears on m1 while m2 is still offline.
        tr1.removeGrant("grant-1")
        let second = await coordinator.loadGrantEditState(
            connectionMachines: [
                McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 1)
            ],
            savedMachines: [m1, m2]
        )
        XCTAssertEqual(second[0].error, "This connection was revoked on this machine.")
    }

    // MARK: - Review finding 1: fail-closed revoke & edit state when owner isn't verified

    func testRevokeFailsClosedWhenOwnerMissingUnreachableOrReassigned() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        final class DeleteCounter: @unchecked Sendable { var count = 0 }
        let deletes = DeleteCounter()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            if req.method == "DELETE" && req.path.hasPrefix("/v1/mcp/connections/") {
                deletes.count += 1
                return .json(200, ["ok": true])
            }
            return .error(404, "not_found")
        }

        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)
        let otherBox = FakeMcpTransport(mcpGrants: true, hostID: "host-other", nodePub: testNodePub(2), relayURL: "https://guest.herdrup.app")
        let otherMachine = McpConnectMachine(id: "m-other", label: "Other Box") {
            McpMachineLink(client: HerdrClient(transport: otherBox), close: {})
        }
        let noCredsMachine = McpConnectMachine(id: "m-nocreds", label: "Office Mac") {
            throw McpGatewayError.message("needs its key or password on this device")
        }

        // Case A: owning machine ("host-office") is not saved on this device; only Other Box is saved and returns mcp_grant_not_found.
        do {
            try await coordinator.revokeConnection(
                cid: "cid-missing",
                connectionMachines: [McpConnectionMachine(hostID: "host-office", machineLabel: "Office Mac", grantID: "grant-live", agentCount: 1)],
                savedMachines: [otherMachine],
                session: session
            )
            XCTFail("revoke must fail closed when owning machine is not saved on this device")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Office Mac"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("not saved on this device"), error.localizedDescription)
        }
        XCTAssertEqual(deletes.count, 0)

        // Case B: saved machine without credentials is passed through as unreachable; revoke fails closed and names it.
        do {
            try await coordinator.revokeConnection(
                cid: "cid-nocreds",
                connectionMachines: [McpConnectionMachine(hostID: "host-office", machineLabel: "Office Mac", grantID: "grant-live", agentCount: 1)],
                savedMachines: [otherMachine, noCredsMachine],
                session: session
            )
            XCTFail("revoke must fail closed when a saved machine lacks credentials")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Office Mac"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("needs its key or password"), error.localizedDescription)
        }
        XCTAssertEqual(deletes.count, 0)

        // Case C: cached host-1 -> m1, then saved host m1 is edited to point at host-different.
        // Revoke must NOT treat mcp_grant_not_found from host-different as proof host-1's grant is gone.
        let realOwner = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app")
        realOwner.seedActiveGrant("grant-cached", agents: ["t1"])
        let pointedElsewhere = FakeMcpTransport(mcpGrants: true, hostID: "host-different", nodePub: testNodePub(3), relayURL: "https://guest.herdrup.app")
        final class SwitchBox: @unchecked Sendable { var useOther = false }
        let switcher = SwitchBox()
        let reassignable = McpConnectMachine(id: "m1", label: "Work Mac") {
            let tr = switcher.useOther ? pointedElsewhere : realOwner
            return McpMachineLink(client: HerdrClient(transport: tr), close: {})
        }
        // Populate hostMachineCache[host-1] = "m1".
        _ = await coordinator.loadGrantEditState(
            connectionMachines: [McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-cached", agentCount: 1)],
            savedMachines: [reassignable]
        )
        // Reassign m1 to another box.
        switcher.useOther = true
        do {
            try await coordinator.revokeConnection(
                cid: "cid-reassigned",
                connectionMachines: [McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-cached", agentCount: 1)],
                savedMachines: [reassignable],
                session: session
            )
            XCTFail("revoke must fail closed when cached saved host now points at a different host_id")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Work Mac"), error.localizedDescription)
        }
        XCTAssertEqual(deletes.count, 0)

        // Case D: edit state must NOT claim "This connection was revoked on this machine." when reassigned or absent.
        let editStates = await coordinator.loadGrantEditState(
            connectionMachines: [McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-cached", agentCount: 1)],
            savedMachines: [reassignable]
        )
        XCTAssertEqual(editStates.count, 1)
        XCTAssertNotEqual(editStates[0].error, "This connection was revoked on this machine.")
        XCTAssertTrue(editStates[0].error?.contains("isn't saved on this device") == true, editStates[0].error ?? "")
    }

    // MARK: - Review finding 2: timed-out grant create revokes late reply and cleans up by device_pub

    func testCreateGrantTimeoutRevokesLateReplyAndFindsLostGrantByDevicePub() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            return .json(200, ["ok": true])
        }
        let devicePub = testNodePub(77)

        // Case A: mcp.grant.create writes the grant and replies after the deadline;
        // follow-up mcp.grant.list finds it by device_pub and revokes it (and late reply also attempts revoke).
        let trSlow = FakeMcpTransport(mcpGrants: true, hostID: "host-slow", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app")
        trSlow.createDelaySeconds = 0.25
        let mSlow = McpConnectMachine(id: "m-slow", label: "Slow Box") {
            McpMachineLink(client: HerdrClient(transport: trSlow), close: {})
        }
        let shortCoordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 0.1)
        do {
            _ = try await shortCoordinator.approve(
                gateway: "https://mcp.herdrup.app",
                requestID: "req-timeout",
                code: "ABCD2345",
                label: "Claude",
                devicePub: devicePub,
                selections: [McpConnectSelection(machineID: "m-slow", agents: ["t1"])],
                machines: [mSlow],
                session: session
            )
            XCTFail("expected timeout failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("timed out"), error.localizedDescription)
        }
        // Wait briefly for the late create response + late revoke handler to finish.
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(trSlow.activeGrantCount, 0, "timed-out grant must be revoked")
        XCTAssertFalse(trSlow.revokedGrantIDs.isEmpty, "late or uncertain cleanup must revoke the created grant")

        // Case B: mcp.grant.create stores the grant before throwing a transport drop;
        // uncertain cleanup finds it via mcp.grant.list by device_pub and revokes it.
        let trLost = FakeMcpTransport(mcpGrants: true, hostID: "host-lost", nodePub: testNodePub(2), relayURL: "https://guest.herdrup.app")
        trLost.dropAfterCreate = true
        let mLost = McpConnectMachine(id: "m-lost", label: "Flaky Box") {
            McpMachineLink(client: HerdrClient(transport: trLost), close: {})
        }
        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)
        do {
            _ = try await coordinator.approve(
                gateway: "https://mcp.herdrup.app",
                requestID: "req-lost",
                code: "ABCD2345",
                label: "Claude",
                devicePub: devicePub,
                selections: [McpConnectSelection(machineID: "m-lost", agents: ["t1"])],
                machines: [mLost],
                session: session
            )
            XCTFail("expected transport failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Flaky Box"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("cleanup uncertain"), error.localizedDescription)
        }
        XCTAssertEqual(trLost.activeGrantCount, 0, "lost-answer grant must be found via mcp.grant.list and revoked")
        XCTAssertEqual(trLost.revokedGrantIDs.count, 1)

        // Case C: create loses answer AND follow-up mcp.grant.list fails -> error names machine as uncertain.
        let trUnreachableAfter = FakeMcpTransport(mcpGrants: true, hostID: "host-down", nodePub: testNodePub(3), relayURL: "https://guest.herdrup.app")
        trUnreachableAfter.dropAfterCreate = true
        trUnreachableAfter.failGrantList = APIError(code: "storage_busy", message: "db locked")
        let mDown = McpConnectMachine(id: "m-down", label: "Down Box") {
            McpMachineLink(client: HerdrClient(transport: trUnreachableAfter), close: {})
        }
        do {
            _ = try await coordinator.approve(
                gateway: "https://mcp.herdrup.app",
                requestID: "req-down",
                code: "ABCD2345",
                label: "Claude",
                devicePub: devicePub,
                selections: [McpConnectSelection(machineID: "m-down", agents: ["t1"])],
                machines: [mDown],
                session: session
            )
            XCTFail("expected failure with uncertain cleanup notice")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("cleanup uncertain on Down Box"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("storage_busy: db locked"), error.localizedDescription)
        }

        // Case D: create honours cancellation on timeout and daemon finishes storing the grant
        // AFTER mcp.grant.list returns empty -> must report uncertain naming the machine.
        let trLateStore = FakeMcpTransport(mcpGrants: true, hostID: "host-late", nodePub: testNodePub(4), relayURL: "https://guest.herdrup.app")
        trLateStore.createDelaySeconds = 0.25
        trLateStore.honourCancellationAndStoreLater = true
        let mLate = McpConnectMachine(id: "m-late", label: "Late Box") {
            McpMachineLink(client: HerdrClient(transport: trLateStore), close: {})
        }
        do {
            _ = try await shortCoordinator.approve(
                gateway: "https://mcp.herdrup.app",
                requestID: "req-late-store",
                code: "ABCD2345",
                label: "Claude",
                devicePub: devicePub,
                selections: [McpConnectSelection(machineID: "m-late", agents: ["t1"])],
                machines: [mLate],
                session: session
            )
            XCTFail("expected timeout with uncertain cleanup notice")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Late Box"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("cleanup uncertain"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("access may still have been granted"), error.localizedDescription)
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(trLateStore.activeGrantCount, 1, "delayed daemon write landed after the empty list")
    }

    // MARK: - Review finding 3: Edit agents preserves archived/inactive granted agents & session pins

    func testEditAgentsIncludesArchivedAndMissingGrantedAgentsAndPreservesPins() async throws {
        let tr = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-1",
            nodePub: testNodePub(1),
            relayURL: "https://guest.herdrup.app",
            agents: [
                ["pane_id": "p1", "terminal_id": "t-active", "name": "Active Agent", "agent": "omp"],
                [
                    "pane_id": "p2",
                    "terminal_id": "t-archived",
                    "name": "Archived Agent",
                    "agent": "claude",
                    "archived": ["at": "2026-12-24T00:00:00Z"],
                ],
            ]
        )
        tr.seedActiveGrantTargets("grant-1", targets: [
            McpAgentTarget(terminalID: "t-active", agentSession: "sess-active"),
            McpAgentTarget(terminalID: "t-archived", agentSession: "sess-archived"),
            McpAgentTarget(terminalID: "t-gone", agentSession: "sess-gone"),
        ])
        let machine = McpConnectMachine(id: "m1", label: "Work Mac") {
            McpMachineLink(client: HerdrClient(transport: tr), close: {})
        }
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        let states = await coordinator.loadGrantEditState(
            connectionMachines: [McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 3)],
            savedMachines: [machine]
        )
        XCTAssertEqual(states.count, 1)
        XCTAssertEqual(states[0].agents.map(\.terminalID), ["t-active", "t-archived", "t-gone"])
        XCTAssertEqual(states[0].agents[1].name, "Archived Agent")
        XCTAssertEqual(states[0].agents[1].title, "Archived")
        XCTAssertEqual(states[0].agents[2].title, "Not currently active")

        // Saving with all 3 selected (and even if an extra selected ID isn't in agents) preserves all pins.
        let targets = McpConnectModel.selectedGrantTargets(
            existing: states[0].grantedTargets,
            agents: [states[0].agents[0]],
            selected: Set(["t-active", "t-archived", "t-gone"])
        )
        XCTAssertEqual(targets, [
            McpAgentTarget(terminalID: "t-active", agentSession: "sess-active"),
            McpAgentTarget(terminalID: "t-archived", agentSession: "sess-archived"),
            McpAgentTarget(terminalID: "t-gone", agentSession: "sess-gone"),
        ])
    }

    // MARK: - Review finding 4: clearCache clears coordinator host-machine hints

    func testClearCacheEvictsHostMachineHint() async {
        let tr1 = FakeMcpTransport(mcpGrants: true, hostID: "host-other", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app")
        let tr2 = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: testNodePub(2), relayURL: "https://guest.herdrup.app")
        tr2.seedActiveGrant("grant-1", agents: ["t1"])

        final class OpenLog: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func record(_ id: String) { lock.withLock { items.append(id) } }
            func take() -> [String] { lock.withLock { defer { items = [] }; return items } }
        }
        let opens = OpenLog()
        let m1 = McpConnectMachine(id: "m1", label: "First") {
            opens.record("m1")
            return McpMachineLink(client: HerdrClient(transport: tr1), close: {})
        }
        let m2 = McpConnectMachine(id: "m2", label: "Second") {
            opens.record("m2")
            return McpMachineLink(client: HerdrClient(transport: tr2), close: {})
        }
        let target = [McpConnectionMachine(hostID: "host-1", machineLabel: "Second", grantID: "grant-1", agentCount: 1)]
        let coordinator = McpConnectCoordinator(machineTimeout: 5)

        // First lookup walks saved order [m1, m2] and caches host-1 -> m2.
        let first = await coordinator.loadGrantEditState(connectionMachines: target, savedMachines: [m1, m2])
        XCTAssertNil(first[0].error)
        XCTAssertEqual(opens.take(), ["m1", "m2"])

        // Cached lookup tries m2 first and never opens m1.
        let second = await coordinator.loadGrantEditState(connectionMachines: target, savedMachines: [m1, m2])
        XCTAssertNil(second[0].error)
        XCTAssertEqual(opens.take(), ["m2"])

        // After clearCache, saved order [m1, m2] is restored.
        await coordinator.clearCache()
        let third = await coordinator.loadGrantEditState(connectionMachines: target, savedMachines: [m1, m2])
        XCTAssertNil(third[0].error)
        XCTAssertEqual(opens.take(), ["m1", "m2"])
    }

    // MARK: - Review round 2: Edit agents baseline refresh & failed/unanswered retry

    func testSaveGrantEditsRefreshesBaselineAndNeverSkipsFailedMachine() async throws {
        let trA = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-a",
            nodePub: testNodePub(1),
            relayURL: "https://guest.herdrup.app",
            agents: [
                ["pane_id": "p1", "terminal_id": "t1", "name": "Agent 1", "agent": "omp"],
                ["pane_id": "p2", "terminal_id": "t2", "name": "Agent 2", "agent": "claude"],
            ]
        )
        trA.seedActiveGrant("grant-a", agents: ["t1"])

        let trB = FakeMcpTransport(
            mcpGrants: true,
            hostID: "host-b",
            nodePub: testNodePub(2),
            relayURL: "https://guest.herdrup.app",
            agents: [
                ["pane_id": "p3", "terminal_id": "t1", "name": "Agent 1", "agent": "omp"],
                ["pane_id": "p4", "terminal_id": "t2", "name": "Agent 2", "agent": "claude"],
            ]
        )
        trB.seedActiveGrant("grant-b", agents: ["t1"])
        trB.failGrantUpdate = APIError(code: "storage_busy", message: "db locked")

        let machines = [
            McpConnectMachine(id: "mA", label: "Machine A") { McpMachineLink(client: HerdrClient(transport: trA), close: {}) },
            McpConnectMachine(id: "mB", label: "Machine B") { McpMachineLink(client: HerdrClient(transport: trB), close: {}) },
        ]
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        let initial = await coordinator.loadGrantEditState(
            connectionMachines: [
                McpConnectionMachine(hostID: "host-a", machineLabel: "Machine A", grantID: "grant-a", agentCount: 1),
                McpConnectionMachine(hostID: "host-b", machineLabel: "Machine B", grantID: "grant-b", agentCount: 1),
            ],
            savedMachines: machines
        )
        XCTAssertEqual(initial.count, 2)

        // Save 1: A adds t2 (succeeds), B adds t2 (fails).
        let sel1: [String: Set<String>] = [
            initial[0].id: ["t1", "t2"],
            initial[1].id: ["t1", "t2"],
        ]
        let res1 = await McpConnectModel.saveGrantEdits(states: initial, selections: sel1) { gid, mid, targets in
            try await coordinator.updateGrantTargets(grantID: gid, machineID: mid, targets: targets, savedMachines: machines)
        }
        XCTAssertNotNil(res1.error)
        XCTAssertEqual(res1.states[0].grantedTerminalIDs, ["t1", "t2"])
        XCTAssertFalse(res1.states[0].baselineUncertain)
        XCTAssertTrue(res1.states[1].baselineUncertain)
        XCTAssertEqual(trA.grantTargets(for: "grant-a")?.map(\.terminalID), ["t1", "t2"])

        // Owner puts A back to ["t1"] and retries Save after B recovers.
        trB.failGrantUpdate = nil
        let sel2: [String: Set<String>] = [
            res1.states[0].id: ["t1"],
            res1.states[1].id: ["t1", "t2"],
        ]
        let res2 = await McpConnectModel.saveGrantEdits(states: res1.states, selections: sel2) { gid, mid, targets in
            try await coordinator.updateGrantTargets(grantID: gid, machineID: mid, targets: targets, savedMachines: machines)
        }
        XCTAssertNil(res2.error)
        XCTAssertEqual(trA.grantTargets(for: "grant-a")?.map(\.terminalID), ["t1"], "A must not be skipped when reverted to its initial selection")
        XCTAssertEqual(trB.grantTargets(for: "grant-b")?.map(\.terminalID), ["t1", "t2"])
        XCTAssertFalse(res2.states[1].baselineUncertain)

        // Unanswered update on one machine (applied on daemon, answer dropped):
        // putting selection back to original must still send update on next Save.
        trA.dropAfterUpdate = true
        let sel3: [String: Set<String>] = [
            res2.states[0].id: ["t1", "t2"],
            res2.states[1].id: ["t1", "t2"],
        ]
        let res3 = await McpConnectModel.saveGrantEdits(states: res2.states, selections: sel3) { gid, mid, targets in
            try await coordinator.updateGrantTargets(grantID: gid, machineID: mid, targets: targets, savedMachines: machines)
        }
        XCTAssertNotNil(res3.error)
        XCTAssertTrue(res3.states[0].baselineUncertain)
        XCTAssertEqual(trA.grantTargets(for: "grant-a")?.map(\.terminalID), ["t1", "t2"])

        trA.dropAfterUpdate = false
        let sel4: [String: Set<String>] = [
            res3.states[0].id: ["t1"],
            res3.states[1].id: ["t1", "t2"],
        ]
        let res4 = await McpConnectModel.saveGrantEdits(states: res3.states, selections: sel4) { gid, mid, targets in
            try await coordinator.updateGrantTargets(grantID: gid, machineID: mid, targets: targets, savedMachines: machines)
        }
        XCTAssertNil(res4.error)
        XCTAssertEqual(trA.grantTargets(for: "grant-a")?.map(\.terminalID), ["t1"], "uncertain machine must not be skipped even when selection matches pre-failure baseline")
    }

    // MARK: - Review round 2: failed host_id check surfaces real reason in both revoke and edit

    func testHostIDCheckFailureReportsRealReasonInRevokeAndEdit() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        final class DeleteCounter: @unchecked Sendable { var count = 0 }
        let deletes = DeleteCounter()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            if req.method == "DELETE" {
                deletes.count += 1
                return .json(200, ["ok": true])
            }
            return .error(404, "not_found")
        }

        let tr = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app")
        tr.failOwnerAccessInfo = APIError(code: "owner_access_unsupported", message: "relay disabled")
        let machine = McpConnectMachine(id: "m1", label: "Work Mac") {
            McpMachineLink(client: HerdrClient(transport: tr), close: {})
        }
        let target = [McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-missing", agentCount: 1)]
        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)

        do {
            try await coordinator.revokeConnection(
                cid: "cid-info-fail",
                connectionMachines: target,
                savedMachines: [machine],
                session: session
            )
            XCTFail("revoke must fail closed when owner_access.info fails")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("owner_access_unsupported: relay disabled"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("not saved on this device"), error.localizedDescription)
        }
        XCTAssertEqual(deletes.count, 0)

        let editStates = await coordinator.loadGrantEditState(connectionMachines: target, savedMachines: [machine])
        XCTAssertEqual(editStates.count, 1)
        let err = editStates[0].error ?? ""
        XCTAssertTrue(err.contains("owner_access_unsupported: relay disabled"), err)
        XCTAssertFalse(err.contains("isn't saved on this device"), err)
    }

    // MARK: - Review finding 6: readable machine/timeout errors

    func testDescribeErrorFormatsAPIErrorAndTimeout() async throws {
        XCTAssertEqual(
            McpConnectModel.describeError(APIError(code: "permission_denied", message: "owner only")),
            "permission_denied: owner only"
        )
        XCTAssertEqual(
            McpConnectModel.describeError(APIError(code: "busy", message: "")),
            "busy"
        )
        XCTAssertEqual(
            McpConnectModel.describeError(WebAccessApproval.Failure.timedOut),
            "timed out"
        )
        let tailscaleErr = McpConnectModel.describeError(TransportError.connectTimedOut(host: "work-mac", onTailnet: true))
        XCTAssertTrue(tailscaleErr.contains("work-mac"), tailscaleErr)
        XCTAssertTrue(tailscaleErr.contains("Tailscale"), tailscaleErr)
        XCTAssertFalse(tailscaleErr.contains("TransportError error"), tailscaleErr)
        XCTAssertEqual(
            McpConnectModel.describeError(AccountError.unreachable),
            "The HerdrUp account service can't be reached."
        )

        // End-to-end: APIError on updateGrantTargets surfaces code + message, never "HerdrKit.APIError error 1".
        let tr = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: testNodePub(1), relayURL: "https://guest.herdrup.app")
        let machine = McpConnectMachine(id: "m1", label: "Work Mac") {
            McpMachineLink(client: HerdrClient(transport: tr), close: {})
        }
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        do {
            _ = try await coordinator.updateGrantTargets(
                grantID: "nonexistent",
                machineID: "m1",
                targets: [McpAgentTarget(terminalID: "t1")],
                savedMachines: [machine]
            )
            XCTFail("expected mcp_grant_not_found")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("mcp_grant_not_found: no MCP grant"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("HerdrKit.APIError"), error.localizedDescription)
        }
    }

    // MARK: - Review finding 7: shared agent mapping and match rules

    func testSharedAgentMappingAndMatchRules() throws {
        let json = """
        [
          {"pane_id": "p1", "terminal_id": "t1", "name": "Builder", "terminal_title_stripped": "Build repo", "agent": "omp"},
          {"pane_id": "p2", "terminal_id": "t2", "terminal_title_stripped": "Fallback Title", "agent": "claude"},
          {"pane_id": "p3", "terminal_id": "t3", "name": "Remote", "machine_id": "remote-1"},
          {"pane_id": "p4", "terminal_id": "t4", "name": "Archived", "archived": {"at": "2026-12-24T00:00:00Z"}}
        ]
        """
        let infos = try JSONDecoder().decode([AgentInfo].self, from: Data(json.utf8))
        let mapped = McpConnectModel.localActiveAgents(from: infos)
        XCTAssertEqual(mapped.map(\.terminalID), ["t1", "t2"])
        XCTAssertEqual(mapped[0].name, "Builder")
        XCTAssertEqual(mapped[1].name, "Fallback Title")

        XCTAssertTrue(mapped[0].matches(query: "build"))
        XCTAssertTrue(mapped[0].matches(query: "OMP"))
        XCTAssertTrue(mapped[0].matches(query: "t1"))
        XCTAssertTrue(mapped[0].matches(query: "   "))
        XCTAssertFalse(mapped[0].matches(query: "codex"))
    }
}

// MARK: - Fake HerdrTransport for MCP grant unit tests

private final class FakeMcpTransport: HerdrTransport, @unchecked Sendable {
    private struct StoredGrant {
        var targets: [McpAgentTarget]
        var devicePub: String
    }

    private let lock = NSLock()
    private let mcpGrants: Bool
    private let hostID: String
    private let nodePub: String
    private let relayURL: String
    private let agents: [[String: Any]]
    private var nextGrant = 0
    private var activeGrants: [String: StoredGrant] = [:]
    private var _revoked: [String] = []
    var createDelaySeconds: TimeInterval = 0
    var honourCancellationAndStoreLater = false
    var dropAfterCreate = false
    var dropAfterUpdate = false
    var failGrantList: APIError?
    var failGrantUpdate: APIError?
    var failOwnerAccessInfo: APIError?

    var revokedGrantIDs: [String] { lock.lock(); defer { lock.unlock() }; return _revoked }
    var activeGrantCount: Int { lock.lock(); defer { lock.unlock() }; return activeGrants.count }
    func grantTargets(for id: String) -> [McpAgentTarget]? { lock.withLock { activeGrants[id]?.targets } }

    init(
        mcpGrants: Bool,
        hostID: String,
        nodePub: String,
        relayURL: String,
        agents: [[String: Any]] = []
    ) {
        self.mcpGrants = mcpGrants
        self.hostID = hostID
        self.nodePub = nodePub
        self.relayURL = relayURL
        self.agents = agents
    }

    func seedActiveGrant(_ id: String, agents: [String] = []) {
        seedActiveGrantTargets(id, targets: agents.map { McpAgentTarget(terminalID: $0) })
    }

    func seedActiveGrantTargets(_ id: String, targets: [McpAgentTarget]) {
        lock.lock(); activeGrants[id] = StoredGrant(targets: targets, devicePub: nodePub); lock.unlock()
    }

    func removeGrant(_ id: String) {
        lock.lock(); activeGrants.removeValue(forKey: id); lock.unlock()
    }

    private static func encodeTargets(_ targets: [McpAgentTarget]) -> [[String: Any]] {
        targets.map { t in
            var dict: [String: Any] = ["terminal_id": t.terminalID]
            if let sess = t.agentSession { dict["agent_session"] = sess }
            return dict
        }
    }

    private static func decodeTargets(_ raw: Any?) -> [McpAgentTarget] {
        (raw as? [[String: Any]] ?? []).compactMap { dict in
            guard let tid = dict["terminal_id"] as? String else { return nil }
            return McpAgentTarget(terminalID: tid, agentSession: dict["agent_session"] as? String)
        }
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        let data = Data(requestLine.utf8)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let id: Any = obj["id"] ?? "1"
        let method = obj["method"] as? String ?? ""
        let params = obj["params"] as? [String: Any] ?? [:]

        if method == "mcp.grant.create" {
            let (delay, honourCancel): (TimeInterval, Bool) = lock.withLock {
                (createDelaySeconds, honourCancellationAndStoreLater)
            }
            if delay > 0 {
                if honourCancel {
                    let reqAgents = Self.decodeTargets(params["agents"])
                    let pub = (params["device_pub"] as? String) ?? nodePub
                    let delayNs = UInt64(delay * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: delayNs)
                    } catch {
                        // Transport caller saw CancellationError, while the daemon finishes storing later.
                        Task.detached { [weak self] in
                            try? await Task.sleep(nanoseconds: delayNs)
                            guard let self else { return }
                            self.lock.withLock {
                                self.nextGrant += 1
                                let gid = "grant-\(self.hostID)-\(self.nextGrant)"
                                self.activeGrants[gid] = StoredGrant(targets: reqAgents, devicePub: pub)
                            }
                        }
                        throw error
                    }
                } else {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            }
        }

        return try lock.withLock {
            let result: [String: Any]
            switch method {
            case "ping":
                result = [
                    "type": "pong",
                    "version": "0.12.0",
                    "protocol": 1,
                    "capabilities": ["mcp_grants": mcpGrants],
                ]
            case "owner_access.info":
                if let err = failOwnerAccessInfo {
                    let errEnvelope: [String: Any] = [
                        "id": id,
                        "error": ["code": err.code, "message": err.message],
                    ]
                    let raw = try JSONSerialization.data(withJSONObject: errEnvelope)
                    return String(decoding: raw, as: UTF8.self)
                }
                result = [
                    "type": "owner_access_info",
                    "protocol": 2,
                    "host_id": hostID,
                    "node_pub": nodePub,
                    "relay_url": relayURL,
                    "version": "0.12.0",
                ]
            case "agent.list":
                result = [
                    "type": "agent_list",
                    "agents": agents,
                ]
            case "mcp.grant.create":
                nextGrant += 1
                let gid = "grant-\(hostID)-\(nextGrant)"
                let reqAgents = Self.decodeTargets(params["agents"])
                let pub = (params["device_pub"] as? String) ?? nodePub
                activeGrants[gid] = StoredGrant(targets: reqAgents, devicePub: pub)
                if dropAfterCreate {
                    throw URLError(.networkConnectionLost)
                }
                result = [
                    "type": "mcp_grant_created",
                    "grant_id": gid,
                    "fingerprint": "SHA256:abcdef0123456789",
                    "host_id": hostID,
                    "node_pub": nodePub,
                    "relay_url": relayURL,
                    "agents": Self.encodeTargets(reqAgents),
                ]
            case "mcp.grant.list":
                if let err = failGrantList {
                    let errEnvelope: [String: Any] = [
                        "id": id,
                        "error": ["code": err.code, "message": err.message],
                    ]
                    let raw = try JSONSerialization.data(withJSONObject: errEnvelope)
                    return String(decoding: raw, as: UTF8.self)
                }
                let list: [[String: Any]] = activeGrants.map { (gid, stored) in
                    [
                        "grant_id": gid,
                        "label": "Claude",
                        "device_pub": stored.devicePub,
                        "fingerprint": "SHA256:abcdef0123456789",
                        "machine_label": "Work Mac",
                        "agents": Self.encodeTargets(stored.targets),
                        "created_ms": 1_700_000_000_000,
                        "revoked": false,
                    ]
                }
                result = [
                    "type": "mcp_grant_list",
                    "grants": list,
                    "relay_url": relayURL,
                ]
            case "mcp.grant.update":
                if let err = failGrantUpdate {
                    let errEnvelope: [String: Any] = [
                        "id": id,
                        "error": ["code": err.code, "message": err.message],
                    ]
                    let raw = try JSONSerialization.data(withJSONObject: errEnvelope)
                    return String(decoding: raw, as: UTF8.self)
                }
                let gid = params["grant_id"] as? String ?? ""
                guard let existing = activeGrants[gid] else {
                    let errEnvelope: [String: Any] = [
                        "id": id,
                        "error": ["code": "mcp_grant_not_found", "message": "no MCP grant"],
                    ]
                    let raw = try JSONSerialization.data(withJSONObject: errEnvelope)
                    return String(decoding: raw, as: UTF8.self)
                }
                let newAgents = Self.decodeTargets(params["agents"])
                activeGrants[gid] = StoredGrant(targets: newAgents, devicePub: existing.devicePub)
                if dropAfterUpdate {
                    throw URLError(.networkConnectionLost)
                }
                result = [
                    "type": "mcp_grant_updated",
                    "grant": [
                        "grant_id": gid,
                        "label": "Claude",
                        "device_pub": existing.devicePub,
                        "fingerprint": "SHA256:abcdef0123456789",
                        "machine_label": "Work Mac",
                        "agents": Self.encodeTargets(newAgents),
                        "created_ms": 1_700_000_000_000,
                        "revoked": false,
                    ],
                ]
            case "mcp.grant.revoke":
                let gid = params["grant_id"] as? String ?? ""
                if activeGrants[gid] == nil {
                    let errEnvelope: [String: Any] = [
                        "id": id,
                        "error": ["code": "mcp_grant_not_found", "message": "no MCP grant"],
                    ]
                    let raw = try JSONSerialization.data(withJSONObject: errEnvelope)
                    return String(decoding: raw, as: UTF8.self)
                }
                activeGrants.removeValue(forKey: gid)
                _revoked.append(gid)
                result = [
                    "type": "mcp_grant_revoked",
                    "grant_id": gid,
                    "revoked": true,
                    "closed_streams": 0,
                ]
            default:
                let errEnvelope: [String: Any] = [
                    "id": id,
                    "error": ["code": "unsupported", "message": method],
                ]
                let raw = try JSONSerialization.data(withJSONObject: errEnvelope)
                return String(decoding: raw, as: UTF8.self)
            }

            let envelope: [String: Any] = ["id": id, "result": result]
            let raw = try JSONSerialization.data(withJSONObject: envelope)
            return String(decoding: raw, as: UTF8.self)
        }
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
