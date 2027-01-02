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
        XCTAssertEqual(listed.map(\.machineLabel), ["Capable", "Old"])
        XCTAssertEqual(listed.map { $0.agents.map(\.terminalID) }, [["t1"], []])
        XCTAssertEqual(listed.map(\.unavailableNote), [nil, "Old: update herdr on it to share its agents"])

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

    // MARK: - Machines behind a saved one

    private func fake(
        _ host: String, origin: String? = nil, mcpGrants: Bool = true, agents: [[String: Any]] = []
    ) -> FakeMcpTransport {
        let fake = FakeMcpTransport(
            mcpGrants: mcpGrants, hostID: host, nodePub: testNodePub(UInt8(host.utf8.last ?? 1)),
            relayURL: "https://guest.herdrup.app", agents: agents)
        fake.originMachineID = origin
        return fake
    }

    private func saved(_ id: String, _ label: String, _ transport: FakeMcpTransport) -> McpConnectMachine {
        McpConnectMachine(id: id, label: label) {
            McpMachineLink(client: HerdrClient(transport: transport), close: {})
        }
    }

    /// An agent of `alias` as the machine in front of it lists it.
    private func remoteAgent(
        _ alias: String, _ label: String, _ terminal: String, origin: String? = nil, reachability: String = "reachable"
    ) -> [String: Any] {
        var agent: [String: Any] = [
            "pane_id": "\(alias)/p-\(terminal)", "terminal_id": "\(alias)/\(terminal)",
            "name": "\(alias)/Agent \(terminal)", "agent": "omp",
            "machine_id": alias, "machine_label": label, "reachability": reachability,
        ]
        agent["origin_machine_id"] = origin
        return agent
    }

    func testMachineIDHelperRoundTrips() {
        let id = McpMachineID.encode(hub: "m1", inner: "garden")
        XCTAssertEqual(McpMachineID.parse(id)?.hub, "m1")
        XCTAssertEqual(McpMachineID.parse(id)?.inner, "garden")
        XCTAssertNil(McpMachineID.parse("2F1C0E9A-6E1B-4C52-9A57-0C9B4D6F1E11"))
        XCTAssertNil(McpMachineID.parse("m1/"))
        XCTAssertNil(McpMachineID.parse("/garden"))
    }

    func testListsMachineBehindASavedOneWithItsLabelAndOwnTerminalIDs() async {
        let hub = fake("host-hub", agents: [
            ["pane_id": "p1", "terminal_id": "t1", "name": "Builder", "agent": "omp"],
            remoteAgent("garden", "Garden Pi", "t7"),
        ])
        hub.behind["garden"] = fake("host-garden")
        let listed = await McpConnectCoordinator(machineTimeout: 5).listAgents(machines: [saved("m1", "Work Mac", hub)])
        XCTAssertEqual(listed.map(\.machineID), ["m1", "m1/garden"])
        XCTAssertEqual(listed.map(\.machineLabel), ["Work Mac", "Garden Pi"])
        XCTAssertEqual(listed.last?.agents.map(\.terminalID), ["t7"])
        XCTAssertEqual(listed.last?.agents.map(\.name), ["Agent t7"])
        XCTAssertEqual(listed.map(\.unavailable), [nil, nil])
    }

    func testMachineSeenTwiceIsListedOncePreferringTheSavedEntry() async {
        let hubA = fake("host-a", origin: "origin-a", agents: [
            remoteAgent("garden", "Garden Pi", "t7", origin: "origin-garden"),
            remoteAgent("shed", "Shed", "t8", origin: "origin-shed", reachability: "unreachable"),
        ])
        let hubB = fake("host-b", origin: "origin-b", agents: [
            remoteAgent("other-garden", "Garden", "t7", origin: "origin-garden"),
            remoteAgent("other-shed", "Shed", "t8", origin: "origin-shed"),
            remoteAgent("a", "Hub A", "t1", origin: "origin-a"),
        ])
        for (hub, names) in [(hubA, ["garden", "shed"]), (hubB, ["other-garden", "other-shed", "a"])] {
            for name in names { hub.behind[name] = fake("host-\(name)") }
        }
        let garden = fake("host-garden", origin: "origin-garden")
        let hubs = [saved("m1", "Hub A", hubA), saved("m2", "Hub B", hubB)]

        // Seen through two: listed once, where it can share.
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        let throughHubs = await coordinator.listAgents(machines: hubs)
        XCTAssertEqual(throughHubs.map(\.machineID), ["m1", "m1/garden", "m2", "m2/other-shed"])

        // Saved as well: the saved entry stays.
        let all = hubs + [saved("m3", "Garden Pi", garden)]
        let withDirect = await coordinator.listAgents(machines: all)
        XCTAssertEqual(withDirect.map(\.machineID), ["m1", "m2", "m2/other-shed", "m3"])

        // Its install ID is still known while it is offline, from earlier or from this device.
        garden.offline = true
        let offline = await coordinator.listAgents(machines: all)
        XCTAssertEqual(offline.map(\.machineID), ["m1", "m2", "m2/other-shed", "m3"])
        XCTAssertEqual(offline.last?.unavailableNote, "Garden Pi is not reachable")
        let known = McpConnectMachine(id: "m3", label: "Garden Pi", originMachineID: "origin-garden") {
            throw URLError(.cannotConnectToHost)
        }
        let fresh = await McpConnectCoordinator(machineTimeout: 5).listAgents(machines: hubs + [known])
        XCTAssertEqual(fresh.map(\.machineID), ["m1", "m2", "m2/other-shed", "m3"])
    }

    func testMachinesThatCannotShareAreNamedWithTheReason() async {
        let hub = fake("host-hub", agents: [
            remoteAgent("old", "Old Box", "t1"),
            remoteAgent("away", "Laptop", "t2"),
            remoteAgent("gone", "Desk", "t3", reachability: "unreachable"),
        ])
        hub.behindErrors["old"] = APIError(
            code: "invalid_request", message: "unknown variant `mcp.grant.list`, expected one of `ping`")
        hub.behindErrors["away"] = APIError(code: "peer_unreachable", message: "no answer")
        // Saved on the hub without agents: only `machine.status` names these.
        hub.savedMachines = [
            ["profile_id": "idle", "display_label": "Idle", "saved_state": "coordinated", "stale": false],
            ["profile_id": "off", "display_label": "Off", "saved_state": "disabled",
             "federation_configured": true, "stale": false],
        ]
        hub.behind["idle"] = fake("host-idle")
        let closed = McpConnectMachine(id: "m2", label: "Closed") { throw URLError(.cannotConnectToHost) }
        let listed = await McpConnectCoordinator(machineTimeout: 5)
            .listAgents(machines: [saved("m1", "Work Mac", hub), closed])
        XCTAssertEqual(listed.map(\.machineLabel), ["Work Mac", "Desk", "Idle", "Laptop", "Old Box", "Closed"])
        XCTAssertEqual(listed.map(\.unavailableNote), [
            nil, "Desk is not reachable", nil, "Laptop is not reachable",
            "Old Box: update herdr on it to share its agents", "Closed is not reachable",
        ])
        XCTAssertTrue(listed.allSatisfy(\.agents.isEmpty))
    }

    func testApproveAndRollbackGoToTheMachineBehind() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        final class Gateway: @unchecked Sendable { var status = 200; var body = "" }
        let gateway = Gateway()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            gateway.body = String(decoding: req.body, as: UTF8.self)
            return gateway.status == 200
                ? AccountServiceStub.Reply(status: 200, body: "{}") : .error(gateway.status, "not_pending")
        }
        let hub = fake("host-hub", agents: [remoteAgent("garden", "Garden Pi", "t7")])
        let garden = fake("host-garden")
        hub.behind["garden"] = garden
        let machines = [saved("m1", "Work Mac", hub)]
        let coordinator = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)
        _ = await coordinator.listAgents(machines: machines)
        func approve() async throws -> McpConnectApproveResult {
            try await coordinator.approve(
                gateway: "https://mcp.herdrup.app", requestID: "req-1", code: "ABCD2345", label: "Claude",
                devicePub: testNodePub(99),
                selections: [McpConnectSelection(machineID: "m1/garden", agents: ["t7"])],
                machines: machines, session: session)
        }

        let approved = try await approve()
        XCTAssertTrue(approved.approved)
        XCTAssertEqual(garden.grantTargets(for: "grant-host-garden-1"), [McpAgentTarget(terminalID: "t7")])
        XCTAssertEqual(garden.createdMachineLabels, ["Garden Pi"])
        XCTAssertEqual(hub.activeGrantCount, 0)
        XCTAssertTrue(gateway.body.contains(#""host_id":"host-garden""#), gateway.body)
        XCTAssertTrue(gateway.body.contains(#""machine_label":"Garden Pi""#), gateway.body)

        // The gateway refuses: the new grant is taken back on the same machine.
        gateway.status = 409
        _ = try? await approve()
        XCTAssertEqual(garden.revokedGrantIDs, ["grant-host-garden-2"])

        // The hub lost the machine after passing the call on: the stored grant is found and revoked.
        garden.createAnswer = APIError(code: "delivery_unknown", message: "no reply")
        do {
            _ = try await approve()
            XCTFail("approve must fail")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("cleanup"), error.localizedDescription)
        }
        XCTAssertFalse(garden.hasActiveGrant(for: "grant-host-garden-3"))
        XCTAssertTrue(hub.routedCalls.allSatisfy { $0.hasSuffix(" garden") })
    }

    // MARK: - Editing: machines the connection does not have yet

    /// "Claude" on Work Mac (t1 of t1, t2) and Linux Box (t3); Garden Pi (t7) is behind Work Mac.
    private struct EditFixture {
        let hub: FakeMcpTransport
        let linux: FakeMcpTransport
        let garden: FakeMcpTransport
        let machines: [McpConnectMachine]
        let session: AccountSession
        let gateway: FakeMcpGateway
        let pending: InMemoryMcpPendingAddStore
        let coordinator: McpConnectCoordinator

        func states(_ connection: McpConnection) async -> [McpMachineGrantEditState] {
            await coordinator.loadEditState(of: connection, savedMachines: machines)
        }

        /// Ticks exactly the agents given by machine label.
        func save(
            _ connection: McpConnection, _ states: [McpMachineGrantEditState], _ ticks: [String: Set<String>]
        ) async -> (states: [McpMachineGrantEditState], error: Error?) {
            let selections = Dictionary(uniqueKeysWithValues: states.map { ($0.id, ticks[$0.machineLabel] ?? []) })
            return await coordinator.saveEdits(
                of: connection, states: states, selections: selections, savedMachines: machines, session: session)
        }
    }

    private func editFixture() -> EditFixture {
        let (session, gwClient, authority) = makeGatewaySession()
        let gateway = FakeMcpGateway()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            return gateway.reply(to: req)
        }
        let hub = fake("host-hub", agents: [
            ["pane_id": "p1", "terminal_id": "t1", "name": "Builder", "agent": "omp"],
            ["pane_id": "p2", "terminal_id": "t2", "name": "Writer", "agent": "omp"],
            remoteAgent("garden", "Garden Pi", "t7"),
        ])
        let linux = fake("host-linux", agents: [["pane_id": "p3", "terminal_id": "t3", "name": "Tests", "agent": "omp"]])
        let garden = fake("host-garden")
        hub.behind["garden"] = garden
        hub.seedActiveGrant("grant-1", agents: ["t1"])
        linux.seedActiveGrant("grant-2", agents: ["t3"])
        for machine in [hub, linux, garden] { machine.log = gateway.log }
        let pending = InMemoryMcpPendingAddStore()
        return EditFixture(
            hub: hub, linux: linux, garden: garden,
            machines: [saved("m1", "Work Mac", hub), saved("m2", "Linux Box", linux)],
            session: session, gateway: gateway, pending: pending,
            coordinator: McpConnectCoordinator(gateway: gwClient, machineTimeout: 5, pendingAdds: pending))
    }

    private func editedConnection(
        canEditMachines: Bool = true, devicePub: String? = nil, extra: [McpConnectionMachine] = []
    ) -> McpConnection {
        McpConnection(
            cid: "cid-1", label: "Claude", clientName: "Claude",
            machines: [
                McpConnectionMachine(hostID: "host-hub", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 1),
                McpConnectionMachine(hostID: "host-linux", machineLabel: "Linux Box", grantID: "grant-2", agentCount: 1),
            ] + extra,
            createdMs: 1, lastUsedMs: 1, canEditMachines: canEditMachines, devicePub: devicePub)
    }

    func testEditOffersTheMachinesTheConnectionLacksAfterItsOwn() async {
        let f = editFixture()
        let states = await f.states(editedConnection())
        XCTAssertEqual(states.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi"])
        XCTAssertEqual(states.map(\.grantedTerminalIDs), [["t1"], ["t3"], []])
        XCTAssertEqual(states[2].agents.map(\.terminalID), ["t7"])
        XCTAssertNil(states[2].error)

        // The machine's name finds it, and its agents with it.
        XCTAssertEqual(McpConnectModel.filterMachines(states, query: "pi").map(\.machineLabel), ["Garden Pi"])
        XCTAssertEqual(McpConnectModel.filterMachines(states, query: "pi")[0].agents.map(\.terminalID), ["t7"])
        XCTAssertEqual(McpConnectModel.filterMachines(states, query: "writer").map { $0.agents.map(\.terminalID) }, [["t2"]])

        // A gateway that cannot add machines: as before.
        let old = await f.states(editedConnection(canEditMachines: false))
        XCTAssertEqual(old.map(\.machineLabel), ["Work Mac", "Linux Box"])
    }

    func testEditKeepsAnUnreachableMachineOnceAndOffersNothingWithoutTheDeviceKey() async {
        let f = editFixture()
        f.linux.offline = true
        let oneOffline = await f.states(editedConnection())
        XCTAssertEqual(oneOffline.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi"])
        XCTAssertNotNil(oneOffline[1].error)

        f.hub.failGrantList = APIError(code: "busy", message: "")
        let noKey = await f.states(editedConnection())
        XCTAssertEqual(noKey.map(\.machineLabel), ["Work Mac", "Linux Box"])
        let keyFromGateway = await f.states(editedConnection(devicePub: testNodePub(7)))
        XCTAssertTrue(keyFromGateway.contains { $0.machineLabel == "Garden Pi" })
    }

    func testSaveAddsThenUpdatesThenRemovesMachines() async throws {
        let f = editFixture()
        let connection = editedConnection()
        let states = await f.states(connection)
        let result = await f.save(connection, states, ["Work Mac": ["t1", "t2"], "Garden Pi": ["t7"]])
        XCTAssertNil(result.error)
        XCTAssertEqual(f.gateway.log.entries, [
            "create host-garden", "POST grant-host-garden-1", "update host-hub", "revoke host-linux", "DELETE grant-2",
        ])
        XCTAssertEqual(f.garden.grantTargets(for: "grant-host-garden-1"), [McpAgentTarget(terminalID: "t7")])
        XCTAssertEqual(f.hub.grantTargets(for: "grant-1")?.map(\.terminalID), ["t1", "t2"])
        XCTAssertEqual(f.linux.activeGrantCount, 0)
        XCTAssertEqual(result.states.map(\.machineLabel), ["Work Mac", "Garden Pi"])
        XCTAssertEqual(f.pending.loadPendingAdds(), [])

        let sent = try XCTUnwrap(f.gateway.posted.first)
        XCTAssertEqual(sent["host_id"] as? String, "host-garden")
        XCTAssertEqual(sent["machine_label"] as? String, "Garden Pi")
        XCTAssertNil(sent["replaces_grant_id"])

        // Saving the same again has nothing left to do.
        let again = await f.save(connection, result.states, ["Work Mac": ["t1", "t2"], "Garden Pi": ["t7"]])
        XCTAssertNil(again.error)
        XCTAssertEqual(f.gateway.log.entries.count, 5)
    }

    func testSaveRollsBackTheNewGrantAndChangesNothingElse() async throws {
        let f = editFixture()
        let connection = editedConnection()
        let states = await f.states(connection)
        let ticks: [String: Set<String>] = ["Work Mac": ["t2"], "Garden Pi": ["t7"]]

        // Refused: no second try.
        f.gateway.postReplies = [409]
        let refused = await f.save(connection, states, ticks)
        XCTAssertNotNil(refused.error)
        XCTAssertEqual(f.gateway.log.entries, ["create host-garden", "POST grant-host-garden-1", "revoke host-garden"])

        // No usable answer: the same request once more, then the grant goes.
        f.gateway.log.clear()
        f.gateway.postReplies = [502, 502]
        let failed = await f.save(connection, refused.states, ticks)
        XCTAssertNotNil(failed.error)
        XCTAssertEqual(f.gateway.log.entries, [
            "create host-garden", "POST grant-host-garden-2", "POST grant-host-garden-2", "revoke host-garden",
        ])
        XCTAssertEqual(f.garden.activeGrantCount, 0)
        XCTAssertEqual(f.hub.grantTargets(for: "grant-1")?.map(\.terminalID), ["t1"])
        XCTAssertEqual(f.linux.activeGrantCount, 1)
        XCTAssertEqual(f.pending.loadPendingAdds(), [])

        // The second try is answered: saved.
        f.gateway.postReplies = [502]
        let saved = await f.save(connection, failed.states, ticks)
        XCTAssertNil(saved.error)
        XCTAssertTrue(f.garden.hasActiveGrant(for: "grant-host-garden-3"))
    }

    func testAGrantThatCouldNotBeTakenBackIsRevokedWhenConnectionsAreNextListed() async throws {
        let f = editFixture()
        let connection = editedConnection()
        let states = await f.states(connection)
        f.gateway.postReplies = [409]
        f.gateway.onPost = { f.hub.behindErrors["garden"] = APIError(code: "peer_unreachable", message: "no answer") }
        let result = await f.save(
            connection, states, ["Work Mac": ["t1"], "Linux Box": ["t3"], "Garden Pi": ["t7"]])
        XCTAssertTrue(result.error.map(McpConnectModel.describeError)?.contains("cleanup failed") == true)
        XCTAssertEqual(f.garden.activeGrantCount, 1)
        XCTAssertEqual(f.pending.loadPendingAdds().map(\.machineID), ["m1/garden"])

        f.hub.behindErrors["garden"] = nil
        try await listConnectionsUntilNothingIsPending(f)
        XCTAssertEqual(f.garden.revokedGrantIDs, ["grant-host-garden-1"])
        XCTAssertTrue(f.hub.hasActiveGrant(for: "grant-1"))
    }

    func testAPendingMachineTheConnectionListsKeepsItsGrant() async throws {
        let f = editFixture()
        f.garden.seedActiveGrant("grant-9", agents: ["t7"])
        f.gateway.listedGrantID = "grant-9"
        let account = try await f.session.requireAccountID()
        f.pending.savePendingAdds([McpPendingAdd(
            account: account, cid: "cid-1", devicePub: testNodePub(UInt8(ascii: "n")), machineID: "m1/garden")])
        try await listConnectionsUntilNothingIsPending(f)
        XCTAssertTrue(f.garden.hasActiveGrant(for: "grant-9"))
    }

    private func listConnectionsUntilNothingIsPending(_ f: EditFixture) async throws {
        let machines = f.machines
        _ = try await f.coordinator.listConnections(savedMachines: { machines }, session: f.session)
        for _ in 0..<200 where !f.pending.loadPendingAdds().isEmpty {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(f.pending.loadPendingAdds(), [])
    }

    func testAMachineWhoseGrantIsGoneIsSharedAgainInItsPlace() async throws {
        let f = editFixture()
        let connection = editedConnection(extra: [
            McpConnectionMachine(hostID: "host-garden", machineLabel: "Garden Pi", grantID: "grant-gone", agentCount: 1),
        ])
        let states = await f.states(connection)
        XCTAssertEqual(states.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi"])
        XCTAssertNil(states[2].error)
        let result = await f.save(
            connection, states, ["Work Mac": ["t1"], "Linux Box": ["t3"], "Garden Pi": ["t7"]])
        XCTAssertNil(result.error)
        XCTAssertEqual(f.gateway.posted.first?["replaces_grant_id"] as? String, "grant-gone")
    }

    private func gardenPi(host: String, grant: String) -> McpConnectionMachine {
        McpConnectionMachine(hostID: host, machineLabel: "Garden Pi", grantID: grant, agentCount: 1)
    }

    func testAMachineBehindAHubKeepsItsRowWhenOnlyItsGrantLookupFails() async {
        let f = editFixture()
        f.garden.seedActiveGrant("grant-3", agents: ["t7"])
        let hub = McpConnectMachine(id: "m1", label: "Work Mac") {
            McpMachineLink(client: HerdrClient(transport: FailingLookupBehindHub(hub: f.hub)), close: {})
        }
        let states = await f.coordinator.loadEditState(
            of: editedConnection(extra: [gardenPi(host: "host-garden", grant: "grant-3")]),
            savedMachines: [hub, f.machines[1]])
        XCTAssertEqual(states.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi"])
        XCTAssertEqual(states.map(\.grantID), ["grant-1", "grant-2", "grant-3"])
        XCTAssertNotNil(states[2].error)
    }

    func testASavedMachineIsShownOnceWhenOnlyItsGrantLookupFails() async {
        let f = editFixture()
        f.linux.failGrantList = APIError(code: "busy", message: "")
        let states = await f.states(editedConnection())
        XCTAssertEqual(states.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi"])
        XCTAssertEqual(states.map(\.grantID), ["grant-1", "grant-2", ""])
        XCTAssertNotNil(states[1].error)

        // Another saved machine of that name, which answered that it is a different one, is offered.
        let other = saved("m3", "Linux Box", fake("host-other"))
        let both = await f.coordinator.loadEditState(of: editedConnection(), savedMachines: f.machines + [other])
        XCTAssertEqual(both.map(\.machineID), ["m1", nil, "m1/garden", "m3"])
        XCTAssertEqual(both.map(\.grantID), ["grant-1", "grant-2", "", ""])
    }

    func testAnOfflineMachineKeepsItsRowBesideAnotherWithItsLabel() async {
        let f = editFixture()
        let shed = fake("host-shed")
        shed.offline = true
        let states = await f.coordinator.loadEditState(
            of: editedConnection(extra: [gardenPi(host: "host-shed", grant: "grant-3")]),
            savedMachines: f.machines + [saved("m3", "Garden Pi", shed)])
        XCTAssertEqual(states.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi", "Garden Pi"])
        XCTAssertEqual(states.map(\.grantID), ["grant-1", "grant-2", "grant-3", ""])
        XCTAssertNotNil(states[2].error)
        XCTAssertEqual(states[3].machineID, "m1/garden")
        XCTAssertNil(states[3].error)
    }

    func testAMachineThatMayBeBehindAnOfflineHubIsNotReplacedByAnotherWithItsLabel() async {
        let f = editFixture()
        let otherHub = fake("host-other-hub")
        otherHub.offline = true
        let states = await f.coordinator.loadEditState(
            of: editedConnection(extra: [gardenPi(host: "host-shed", grant: "grant-3")]),
            savedMachines: f.machines + [saved("m3", "Studio", otherHub)])
        XCTAssertEqual(states.map(\.machineLabel), ["Work Mac", "Linux Box", "Garden Pi", "Garden Pi", "Studio"])
        XCTAssertEqual(states.map(\.grantID), ["grant-1", "grant-2", "grant-3", "", ""])
        XCTAssertNotNil(states[2].error)
        XCTAssertNil(states[3].error)
    }

    func testAMachineCanOnlyBeEmptiedWhereTheGatewayCanRemoveIt() async {
        let f = editFixture()
        let states = await f.states(editedConnection())
        let own = Array(states.prefix(2))
        let emptied = [own[0].id: Set(["t1"]), own[1].id: []]
        XCTAssertTrue(McpConnectModel.canSaveEdits(states, selections: emptied, canEditMachines: true))
        XCTAssertFalse(McpConnectModel.canSaveEdits(own, selections: emptied, canEditMachines: false))
        XCTAssertFalse(McpConnectModel.canSaveEdits(states, selections: [:], canEditMachines: true))
    }

    func testSleepingAgentsAreCountedByMachine() async {
        var asleepBehind = remoteAgent("garden", "Garden Pi", "t7")
        asleepBehind["archived"] = ["at": "2026-12-01T00:00:00Z"]
        var second = remoteAgent("garden", "Garden Pi", "t8")
        second["archived"] = ["at": "2026-12-01T00:00:00Z"]
        let hub = fake("host-hub", agents: [
            ["pane_id": "p1", "terminal_id": "t1", "name": "Builder", "agent": "omp"],
            ["pane_id": "p2", "terminal_id": "t2", "name": "Old", "archived": ["at": "2026-12-01T00:00:00Z"]],
            asleepBehind, second,
        ])
        let garden = fake("host-garden")
        hub.behind["garden"] = garden
        let machines = [saved("m1", "Work Mac", hub)]
        let coordinator = McpConnectCoordinator(machineTimeout: 5)
        let listed = await coordinator.listAgents(machines: machines)
        XCTAssertEqual(listed.map(\.machineLabel), ["Work Mac", "Garden Pi"])
        XCTAssertEqual(listed.map { $0.agents.map(\.terminalID) }, [["t1"], []])
        XCTAssertEqual(listed.map(\.asleepNote), ["1 asleep. Wake it to share.", "2 asleep. Wake them to share."])
        XCTAssertEqual(McpConnectModel.filterMachines(listed, query: "garden").map(\.asleep), [2])

        // In the editor a granted sleeping agent is listed, so only the others are counted.
        hub.seedActiveGrant("grant-1", agents: ["t1", "t2"])
        let states = await coordinator.loadEditState(of: editedConnection(), savedMachines: machines)
        XCTAssertEqual(states[0].agents.map(\.terminalID), ["t1", "t2"])
        XCTAssertNil(states[0].asleepNote)
        XCTAssertEqual(states.last?.asleepNote, "2 asleep. Wake them to share.")
    }

    func testEditUpdateAndRevokeReachTheMachineBehindWithoutRememberedOwner() async throws {
        let (session, gwClient, authority) = makeGatewaySession()
        final class Counter: @unchecked Sendable { var deletes = 0 }
        let counter = Counter()
        AccountServiceStub.handler = { req in
            if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
            counter.deletes += 1
            return AccountServiceStub.Reply(status: 200, body: "{}")
        }
        let hub = fake("host-hub", agents: [
            ["pane_id": "p1", "terminal_id": "t7", "name": "Not this one", "agent": "omp"],
            remoteAgent("garden", "Garden Pi", "t7"), remoteAgent("garden", "Garden Pi", "t8"),
        ])
        let garden = fake("host-garden")
        garden.seedActiveGrant("grant-1", agents: ["t7"])
        hub.behind["garden"] = garden
        let machines = [saved("m1", "Work Mac", hub)]
        let connection = [
            McpConnectionMachine(hostID: "host-garden", machineLabel: "Garden Pi", grantID: "grant-1", agentCount: 1)
        ]

        let editing = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)
        let state = await editing.loadGrantEditState(connectionMachines: connection, savedMachines: machines)[0]
        XCTAssertNil(state.error)
        XCTAssertEqual(state.machineID, "m1/garden")
        XCTAssertEqual(state.agents.map(\.name), ["Agent t7", "Agent t8"])
        XCTAssertEqual(state.grantedTerminalIDs, ["t7"])
        _ = try await editing.updateGrantTargets(
            grantID: "grant-1", machineID: "m1/garden",
            targets: [McpAgentTarget(terminalID: "t8")], savedMachines: machines)
        XCTAssertEqual(garden.grantTargets(for: "grant-1"), [McpAgentTarget(terminalID: "t8")])

        // Offline: the connection is kept, also by a coordinator that remembers nothing.
        let fresh = McpConnectCoordinator(gateway: gwClient, machineTimeout: 5)
        hub.behindErrors["garden"] = APIError(code: "peer_unreachable", message: "no answer")
        do {
            try await fresh.revokeConnection(
                cid: "cid-1", connectionMachines: connection, savedMachines: machines, session: session)
            XCTFail("revoke must fail while the machine is offline")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Garden Pi"), error.localizedDescription)
        }
        XCTAssertEqual(counter.deletes, 0)

        hub.behindErrors["garden"] = nil
        try await fresh.revokeConnection(
            cid: "cid-1", connectionMachines: connection, savedMachines: machines, session: session)
        XCTAssertEqual(garden.revokedGrantIDs, ["grant-1"])
        XCTAssertEqual(counter.deletes, 1)

        // Already gone: enough where that machine is the known owner, not where it is a guess.
        try await fresh.revokeConnection(
            cid: "cid-1", connectionMachines: connection, savedMachines: machines, session: session)
        XCTAssertEqual(counter.deletes, 2)
        do {
            try await McpConnectCoordinator(gateway: gwClient, machineTimeout: 5).revokeConnection(
                cid: "cid-1", connectionMachines: connection, savedMachines: machines, session: session)
            XCTFail("an unverified owner must not count as revoked")
        } catch {}
        XCTAssertEqual(counter.deletes, 2)
    }

    func testTheLinkToAHubStaysOpenUntilTheMachinesBehindItWereAsked() async throws {
        let (_, gwClient, _) = makeGatewaySession()
        let hub = fake("host-hub", agents: [remoteAgent("garden", "Garden Pi", "t7")])
        let garden = fake("host-garden")
        garden.seedActiveGrant("grant-1", agents: ["t7"])
        hub.behind["garden"] = garden
        let closed = expectation(description: "the link is closed once")
        let machine = McpConnectMachine(id: "m1", label: "Work Mac") {
            McpMachineLink(client: HerdrClient(transport: hub), close: {
                hub.offline = true
                closed.fulfill()
            })
        }
        let state = await McpConnectCoordinator(gateway: gwClient, machineTimeout: 5).loadGrantEditState(
            connectionMachines: [
                McpConnectionMachine(hostID: "host-garden", machineLabel: "Garden Pi", grantID: "grant-1", agentCount: 1)
            ], savedMachines: [machine])[0]
        XCTAssertNil(state.error)
        XCTAssertEqual(state.grantedTerminalIDs, ["t7"])
        await fulfillment(of: [closed], timeout: 5)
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

/// A signed-in session and a gateway client, both against `AccountServiceStub`.
func makeGatewaySession() -> (AccountSession, McpGatewayClient, StubAuthority) {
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

/// What the fake machines and the fake gateway were asked, in one order.
final class McpCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [String] = []
    var entries: [String] { lock.withLock { _entries } }
    func append(_ entry: String) { lock.withLock { _entries.append(entry) } }
    func clear() { lock.withLock { _entries = [] } }
}

/// The gateway's machine calls of the connection "cid-1".
final class FakeMcpGateway: @unchecked Sendable {
    let log = McpCallLog()
    /// Statuses of the next POSTs; 200 after them.
    var postReplies: [Int] = []
    var onPost: () -> Void = {}
    /// The grant of "cid-1" in the connection list.
    var listedGrantID = "grant-1"
    private(set) var posted: [[String: Any]] = []

    func reply(to req: AccountServiceStub.Request) -> AccountServiceStub.Reply {
        let path = "/v1/mcp/connections/cid-1/machines"
        switch req.method {
        case "POST" where req.path == path:
            let machines = req.json["machines"] as? [[String: Any]] ?? []
            posted += machines
            log.append("POST " + machines.compactMap { $0["grant_id"] as? String }.joined(separator: " "))
            onPost()
            let status = postReplies.isEmpty ? 200 : postReplies.removeFirst()
            return status == 200 ? .json(200, ["ok": true]) : .error(status, "duplicate_host")
        case "DELETE" where req.path.hasPrefix(path + "/"):
            log.append("DELETE " + req.path.dropFirst(path.count + 1))
            return .json(200, ["ok": true])
        case "GET" where req.path == "/v1/mcp/connections":
            return AccountServiceStub.Reply(status: 200, body: """
            [{"cid":"cid-1","label":"Claude","client_name":"Claude","created_ms":1,"last_used_ms":2,"can_edit_machines":true,
              "machines":[{"host_id":"h","machine_label":"M","grant_id":"\(listedGrantID)","agent_count":1}]}]
            """)
        default:
            return .error(404, "not_found")
        }
    }
}

/// One connection to `hub` on which the grant lookup cannot read the machines behind it. Only
/// the lookup asks the hub for its own grants; the connection that lists agents never does.
private final class FailingLookupBehindHub: HerdrTransport, @unchecked Sendable {
    private let hub: FakeMcpTransport
    private let lock = NSLock()
    private var isLookup = false

    init(hub: FakeMcpTransport) { self.hub = hub }

    func roundTrip(_ requestLine: String) async throws -> String {
        let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
        if request?["method"] as? String == "mcp.grant.list" {
            let isRouted = (request?["params"] as? [String: Any])?["machine"] != nil
            let fails = lock.withLock {
                if !isRouted { isLookup = true }
                return isRouted && isLookup
            }
            if fails { throw URLError(.networkConnectionLost) }
        }
        return try await hub.roundTrip(requestLine)
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> { hub.stream(requestLine) }
}

final class FakeMcpTransport: HerdrTransport, @unchecked Sendable {
    var log: McpCallLog?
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
    var originMachineID: String?
    var offline = false
    /// `machine.status` entries; nil answers like a herdr without the call.
    var savedMachines: [[String: Any]]?
    /// Machines this one routes `mcp.grant.*` to, or the error it answers for them.
    var behind: [String: FakeMcpTransport] = [:]
    var behindErrors: [String: APIError] = [:]
    /// Answers `mcp.grant.create` with this error after storing the grant.
    var createAnswer: APIError?
    private var _routedCalls: [String] = []
    private var _createdMachineLabels: [String] = []

    var routedCalls: [String] { lock.withLock { _routedCalls } }
    var createdMachineLabels: [String] { lock.withLock { _createdMachineLabels } }
    func hasActiveGrant(for id: String) -> Bool { lock.withLock { activeGrants[id] != nil } }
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

    private static func errorReply(_ id: Any, _ error: APIError) throws -> String {
        let raw = try JSONSerialization.data(withJSONObject: [
            "id": id, "error": ["code": error.code, "message": error.message],
        ])
        return String(decoding: raw, as: UTF8.self)
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        let data = Data(requestLine.utf8)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let id: Any = obj["id"] ?? "1"
        let method = obj["method"] as? String ?? ""
        let params = obj["params"] as? [String: Any] ?? [:]

        if offline { throw URLError(.cannotConnectToHost) }
        if method.hasPrefix("mcp.grant."), let machine = params["machine"] as? String {
            lock.withLock { _routedCalls.append("\(method) \(machine)") }
            if let error = behindErrors[machine] { return try Self.errorReply(id, error) }
            guard let inner = behind[machine] else {
                return try Self.errorReply(id, APIError(code: "machine_not_found", message: "no machine \(machine)"))
            }
            var routed = obj
            routed["params"] = params.filter { $0.key != "machine" }
            let line = try JSONSerialization.data(withJSONObject: routed)
            return try await inner.roundTrip(String(decoding: line, as: UTF8.self))
        }
        if ["mcp.grant.create", "mcp.grant.update", "mcp.grant.revoke"].contains(method) {
            log?.append("\(method.dropFirst("mcp.grant.".count)) \(hostID)")
        }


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
                var list: [String: Any] = [
                    "type": "agent_list",
                    "agents": agents,
                ]
                list["origin_machine_id"] = originMachineID
                result = list
            case "machine.status" where savedMachines != nil:
                let entries = (savedMachines ?? []).map { ($0["profile_id"] as? String ?? "", $0) }
                result = [
                    "type": "machine_status",
                    "machines": Dictionary(uniqueKeysWithValues: entries),
                ]
            case "mcp.grant.create":
                nextGrant += 1
                let gid = "grant-\(hostID)-\(nextGrant)"
                let reqAgents = Self.decodeTargets(params["agents"])
                let pub = (params["device_pub"] as? String) ?? nodePub
                activeGrants[gid] = StoredGrant(targets: reqAgents, devicePub: pub)
                _createdMachineLabels.append(params["machine_label"] as? String ?? "")
                if let createAnswer { return try Self.errorReply(id, createAnswer) }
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
