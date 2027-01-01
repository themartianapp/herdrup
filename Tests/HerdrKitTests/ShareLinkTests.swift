import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HerdrKit

/// One link per person: made in order, taken back completely when a step fails, listed by
/// person and ended everywhere.
final class ShareLinkTests: XCTestCase {
    private static let secret = String(repeating: "S", count: 43)
    private static let code = String(repeating: "c", count: 34)
    private static let inviteURL = "https://mcp.herdrup.app/i/\(secret)/mcp"
    private static let chatURL = "https://guest.herdrup.app/i/\(code)"

    override func setUp() {
        super.setUp()
        AccountServiceStub.reset()
    }

    override func tearDown() {
        AccountServiceStub.reset()
        super.tearDown()
    }

    // MARK: - A gateway, a machine and a chat

    private final class World: @unchecked Sendable {
        let machine = FakeMcpTransport(mcpGrants: true, hostID: "host-1", nodePub: World.pub(1),
                                       relayURL: "https://guest.herdrup.app")
        let store = InMemoryShareRecordStore()
        let links: ShareLinks
        private let gateway: McpGatewayClient
        private let clock = LockedDate()
        private let lock = NSLock()
        private var _steps: [String] = []
        private var _faults: [String: AccountServiceStub.Reply] = [:]
        private var _invites: [[String: Any]] = []
        private var _connections: [[String: Any]] = []

        var steps: [String] { lock.withLock { _steps } }
        var now: Date { get { clock.value } set { clock.value = newValue } }
        /// Answers for "POST", "PUT" and "DELETE" on invites, or "GET" on their list.
        func fail(_ method: String, _ reply: AccountServiceStub.Reply?) { lock.withLock { _faults[method] = reply } }
        func setInvites(_ list: [[String: Any]]) { lock.withLock { _invites = list } }
        func setConnections(_ list: [[String: Any]]) { lock.withLock { _connections = list } }
        func note(_ step: String) { lock.withLock { _steps.append(step) } }

        static func pub(_ seed: UInt8) -> String {
            Data((0..<32).map { seed &+ UInt8($0) }).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        init(signedIn: Bool = true, behind: [String: FakeMcpTransport] = [:]) {
            let (session, gateway, authority) = makeGatewaySession()
            self.gateway = gateway
            let account = signedIn ? session : makeStubSession(store: InMemoryAccountTokenStore(refreshToken: nil))
            machine.behind = behind
            let tr = machine
            let clock = clock
            links = ShareLinks(
                coordinator: McpConnectCoordinator(gateway: gateway, machineTimeout: 2), session: account, store: store,
                machines: { [McpConnectMachine(id: "m1", label: "Work Mac") {
                    McpMachineLink(client: HerdrClient(transport: tr), close: {})
                }] },
                now: { clock.value })
            AccountServiceStub.handler = { [weak self] req in
                if req.path.hasPrefix("/v1/auth/") { return authority.handle(req) ?? .error(404, "not_found") }
                return self?.answer(req) ?? .error(404, "not_found")
            }
        }

        /// The same device and machine after signing out.
        func signedOutLinks() -> ShareLinks {
            let tr = machine, clock = clock
            return ShareLinks(
                coordinator: McpConnectCoordinator(gateway: gateway, machineTimeout: 2),
                session: makeStubSession(store: InMemoryAccountTokenStore(refreshToken: nil)), store: store,
                machines: { [McpConnectMachine(id: "m1", label: "Work Mac") {
                    McpMachineLink(client: HerdrClient(transport: tr), close: {})
                }] },
                now: { clock.value })
        }

        private func answer(_ req: AccountServiceStub.Request) -> AccountServiceStub.Reply {
            let grants = machine.activeGrantCount
            return lock.withLock {
                if req.path.hasPrefix("/v1/mcp/connections") {
                    if req.method == "GET" { return Self.list(_connections) }
                    _steps.append("remove connection, \(grants) grants")
                    return .json(200, ["ok": true])
                }
                guard req.path.hasPrefix("/v1/mcp/invites") else { return .error(404, "not_found") }
                if req.method != "GET" { _steps.append("\(req.method) invite, \(grants) grants") }
                if let fault = _faults[req.method] { return fault }
                switch req.method {
                case "GET": return Self.list(_invites)
                case "POST":
                    return .json(200, ["invite_id": "inv-ai-1", "device_pub": World.pub(9), "expires_ms": 1,
                                       "url": ShareLinkTests.inviteURL])
                default: return .json(200, ["ok": true, "expires_ms": 1])
                }
            }
        }

        private static func list(_ items: [[String: Any]]) -> AccountServiceStub.Reply {
            let data = (try? JSONSerialization.data(withJSONObject: items)) ?? Data("[]".utf8)
            return AccountServiceStub.Reply(status: 200, body: String(decoding: data, as: UTF8.self))
        }

        func create(_ request: ShareLinkRequest? = nil, chatURL: String = ShareLinkTests.chatURL,
                    chatError: Error? = nil) async throws -> ShareLinkMade {
            try await links.create(request ?? ShareLinkTests.request()) { [self] in
                note("chat, \(machine.activeGrantCount) grants")
                if let chatError { throw chatError }
                return ShareLinkTests.created(chatURL)
            }
        }
    }

    private final class LockedDate: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)
        var value: Date { get { lock.withLock { date } } set { lock.withLock { date = newValue } } }
    }

    private static func request(machineID: String? = "m1", innerID: String? = nil, otherSession: Bool = false,
                                terminalIDs: [String] = ["t-llm"]) -> ShareLinkRequest {
        ShareLinkRequest(name: "Nike", from: "Jerry", what: "llm-opt", machineID: machineID, innerID: innerID,
                         machineLabel: innerID == nil ? "Work Mac" : "Garden Pi", otherSession: otherSession,
                         terminalIDs: terminalIDs, agentNames: terminalIDs.isEmpty ? [] : ["llm-opt"])
    }

    private static func created(_ webURL: String) -> GuestInviteCreated {
        GuestInviteCreated(invite: GuestInviteRecord(inviteID: "inv-chat-1", name: "Nike", grant: nil),
                           url: "herdrup://guest-invite#x", webURL: webURL)
    }

    /// Nothing of an AI app part is left: no grant, no record.
    private func assertNothingLeft(_ world: World, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(world.machine.activeGrantCount, 0, "grant left", file: file, line: line)
        XCTAssertEqual(try world.store.loadShareRecords(), [], "record left", file: file, line: line)
    }

    // MARK: - Making a link

    func testOneLinkForTheBrowserAndAIAppsMadeInOrder() async throws {
        let world = World()
        let made = try await world.create()

        XCTAssertEqual(made.url, "https://mcp.herdrup.app/i/\(Self.secret)/\(Self.code)")
        XCTAssertNil(made.reason)
        XCTAssertNil(made.leftover)
        // The grant exists before the invite is finished, and the chat link comes last.
        XCTAssertEqual(world.steps, ["POST invite, 0 grants", "PUT invite, 1 grants", "chat, 1 grants"])

        let finish = try XCTUnwrap(AccountServiceStub.requests(to: "/v1/mcp/invites/inv-ai-1").first?.json)
        XCTAssertEqual(finish["label"] as? String, "Nike")
        XCTAssertEqual(finish["from"] as? String, "Jerry")
        XCTAssertEqual(finish["what"] as? String, "llm-opt")

        let record = try XCTUnwrap(world.store.loadShareRecords().first)
        XCTAssertEqual(record.guestInviteID, "inv-chat-1")
        let stored = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(stored.contains(Self.secret), "the link's secret must not be stored")
        XCTAssertFalse(stored.contains(Self.code), "the chat code must not be stored")
    }

    func testChatLinkAloneWhenNoAIAppPartIsPossible() async throws {
        let cases: [(what: String, signedIn: Bool, ShareLinkRequest, ShareLinkReason)] = [
            ("signed out", false, Self.request(), .signedOut),
            ("not saved", true, Self.request(machineID: nil), .unsaved),
            ("named session", true, Self.request(otherSession: true), .otherSession),
            ("empty folder", true, Self.request(terminalIDs: []), .noAgents),
        ]
        for (what, signedIn, request, reason) in cases {
            let world = World(signedIn: signedIn)
            let made = try await world.create(request)
            XCTAssertEqual(made.reason, reason, what)
            XCTAssertEqual(made.url, Self.chatURL, what)
            XCTAssertEqual(world.steps, ["chat, 0 grants"], what)
            try assertNothingLeft(world)
        }
        for (status, code, reason) in [(404, "not_found", ShareLinkReason.notOffered),
                                       (409, "too_many_invites", .tooMany), (500, "boom", .failed)] {
            let world = World()
            world.fail("POST", .error(status, code))
            let made = try await world.create()
            XCTAssertEqual(made.reason, reason, code)
            XCTAssertEqual(made.url, Self.chatURL, code)
            try assertNothingLeft(world)
        }
    }

    func testAMachineThatCannotGrantLeavesTheChatLink() async throws {
        let offline = World()
        offline.machine.offline = true
        let first = try await offline.create()
        XCTAssertEqual(first.reason, .failed)
        XCTAssertNil(first.leftover)
        XCTAssertEqual(offline.steps, ["POST invite, 0 grants", "DELETE invite, 0 grants", "chat, 0 grants"])

        let behind = World()
        behind.machine.behindErrors["pi"] = APIError(code: "unsupported", message: "no grants")
        let second = try await behind.create(Self.request(innerID: "pi"))
        XCTAssertEqual(second.reason, .updateMachine("Garden Pi"))
        XCTAssertEqual(second.url, Self.chatURL)
        try assertNothingLeft(behind)
    }

    func testAnAgentBehindTheMachineIsGrantedThere() async throws {
        let inner = FakeMcpTransport(mcpGrants: true, hostID: "host-pi", nodePub: World.pub(3), relayURL: "https://guest.herdrup.app")
        let world = World(behind: ["pi": inner])
        let made = try await world.create(Self.request(innerID: "pi"))
        XCTAssertNil(made.reason)
        XCTAssertEqual(inner.activeGrantCount, 1)
        XCTAssertEqual(world.machine.activeGrantCount, 0)
        let id = try XCTUnwrap(made.appID)
        try await world.links.stop(id: id, machines: [])
        XCTAssertEqual(inner.activeGrantCount, 0)
        XCTAssertEqual(try world.store.loadShareRecords(), [])
    }

    // MARK: - Taking a half-made link back

    func testEveryLaterFailureTakesTheAIAppPartBack() async throws {
        let refused = World()
        refused.fail("PUT", .error(500, "boom"))
        let made = try await refused.create()
        XCTAssertEqual(made.reason, .failed)
        XCTAssertNil(made.leftover)
        XCTAssertEqual(made.url, Self.chatURL)
        XCTAssertEqual(refused.steps, ["POST invite, 0 grants", "PUT invite, 1 grants",
                                       "DELETE invite, 1 grants", "chat, 0 grants"])
        try assertNothingLeft(refused)

        let noChat = World()
        do {
            _ = try await noChat.create(chatError: APIError(code: "agent_not_found", message: "gone"))
            XCTFail("a refused chat link shares nothing")
        } catch let failure as ShareLinkFailure {
            XCTAssertEqual((failure.cause as? APIError)?.code, "agent_not_found")
            XCTAssertNil(failure.leftover)
        }
        XCTAssertEqual(noChat.steps.last, "DELETE invite, 1 grants")
        try assertNothingLeft(noChat)

        let longLink = World()
        let long = "https://guest.herdrup.app/i/" + String(repeating: "x", count: 200)
        let chatOnly = try await longLink.create(chatURL: long)
        XCTAssertEqual(chatOnly.reason, .oldHerdr)
        XCTAssertEqual(chatOnly.url, long)
        try assertNothingLeft(longLink)
    }

    func testAGrantAnswerThatGotLostIsTakenBack() async throws {
        let world = World()
        world.machine.dropAfterCreate = true
        let made = try await world.create()
        XCTAssertEqual(made.reason, .failed)
        XCTAssertEqual(made.url, Self.chatURL)
        try assertNothingLeft(world)
    }

    func testAnUndoThatFailsIsSaidAndTriedAgainWithTheList() async throws {
        let world = World()
        world.fail("DELETE", .error(503, "down"))
        do {
            _ = try await world.create(chatError: APIError(code: "agent_not_found", message: "gone"))
            XCTFail("a refused chat link shares nothing")
        } catch let failure as ShareLinkFailure {
            let leftover = try XCTUnwrap(failure.leftover)
            XCTAssertTrue(leftover.hasPrefix("The AI app part couldn't be taken back"), leftover)
            XCTAssertFalse(leftover.contains(Self.secret))
        }
        XCTAssertEqual(world.machine.activeGrantCount, 0, "the grant still goes")
        XCTAssertEqual(try world.store.loadShareRecords().map(\.abandoned), [true])

        world.fail("DELETE", nil)
        _ = try await world.links.list()
        await world.links.cleaning?.value
        XCTAssertEqual(try world.store.loadShareRecords(), [])
    }

    func testDiscardingALinkNobodySawEndsBothParts() async throws {
        let world = World()
        let made = try await world.create()
        let problems = await world.links.discard(made) { id in world.note("cancel \(id)") }
        XCTAssertEqual(problems, [])
        XCTAssertEqual(world.steps.last, "cancel inv-chat-1")
        try assertNothingLeft(world)

        let kept = World()
        let again = try await kept.create()
        kept.machine.offline = true
        let left = await kept.links.discard(again) { _ in throw APIError(code: "internal", message: "no") }
        XCTAssertEqual(left.count, 2)
    }

    // MARK: - The list

    private static func connection(_ id: String, label: String = "Nike", grant: String = "g", used: Int64 = 5,
                                   client: String = "Claude", ended: String? = nil) -> [String: Any] {
        var item: [String: Any] = [
            "cid": id, "label": label, "client_name": client, "created_ms": 1, "last_used_ms": used,
            "machines": [["host_id": "host-1", "machine_label": "Work Mac", "grant_id": grant, "agent_count": 2]],
        ]
        if let ended { item["ended_ms"] = 9; item["end_reason"] = ended }
        return item
    }

    func testListTiesLinksToTheSharesOfThisDevice() async throws {
        let world = World()
        _ = try await world.create()
        world.setInvites([["invite_id": "inv-ai-1", "label": "Nike", "machines": [], "created_ms": 1, "expires_ms": 2]])
        world.setConnections([Self.connection("cid-own", label: "Nike")])
        let listed = try await world.links.list()
        XCTAssertEqual(listed.map(\.id), ["cid-own", "inv-ai-1"])
        XCTAssertEqual(listed.map(\.known), [false, true])
        XCTAssertEqual(listed.map(\.open), [false, true])
        XCTAssertEqual(listed[1].guestInviteID, "inv-chat-1")

        // Opened: the invite's id is now its connection's.
        world.setInvites([])
        world.setConnections([Self.connection("inv-ai-1", label: "Renamed")])
        let opened = try await world.links.list()
        XCTAssertEqual(opened.map(\.name), ["Nike"])
        XCTAssertEqual(opened.first?.appName, "AI app (Claude)")
        XCTAssertEqual(opened.first?.detail, "llm-opt on Work Mac")
    }

    /// A share outlives the sign-in it was made with: signed out, or under another account, it
    /// is still listed and still ended on its machine, and the gateway is told later.
    func testSharesOfAnAccountNotSignedInAreListedAndEnded() async throws {
        for signedOut in [true, false] {
            let world = World()
            _ = try await world.create()
            let made = try XCTUnwrap(try world.store.loadShareRecords().first)
            var links = world.links
            if signedOut {
                links = world.signedOutLinks()
            } else {
                try world.store.saveShareRecords([ShareRecord(
                    id: made.id, account: "another", name: made.name, agents: made.agents,
                    guestInviteID: made.guestInviteID, createdMs: made.createdMs, grants: made.grants, abandoned: nil)])
            }
            let listed = try await links.list()
            XCTAssertEqual(listed.map(\.name), ["Nike"])
            XCTAssertEqual(listed.first?.recorded, true)
            XCTAssertEqual(listed.first?.detail, "llm-opt on Work Mac")

            world.machine.offline = true
            do {
                try await links.stop(id: made.id, machines: listed[0].machines)
                XCTFail("a grant that still works must not read as stopped")
            } catch {}
            let kept = try await links.list()
            XCTAssertEqual(kept.count, 1, "what is still shared stays listed")
            world.machine.offline = false
            try await links.stop(id: made.id, machines: listed[0].machines)
            XCTAssertEqual(world.machine.activeGrantCount, 0)
            XCTAssertFalse(world.steps.contains { $0.hasPrefix("DELETE") }, "\(world.steps)")
            let after = try await links.list()
            XCTAssertEqual(after, [])

            guard signedOut else { continue }
            // Its account is back: the link is withdrawn, and never listed meanwhile.
            world.setInvites([["invite_id": "inv-ai-1", "label": "Nike", "machines": [], "created_ms": 1, "expires_ms": 2]])
            let back = try await world.links.list()
            XCTAssertEqual(back, [])
            await world.links.cleaning?.value
            XCTAssertTrue(world.steps.contains("DELETE invite, 0 grants"), "\(world.steps)")
            try assertNothingLeft(world)
        }
    }

    func testALinkWhoseMachineDidNotAnswerSaysItsChatPartWasNotChecked() {
        let link = Self.link("l1", "Ada", open: true, chat: "i1", expires: 100)
        func state(_ complete: Bool) -> String? {
            Sharer.group(chats: [], invites: [], links: [link], nowMs: 10, complete: complete).first?.unopened.first?.state
        }
        XCTAssertEqual(state(true), "Link not opened in an AI app yet")
        XCTAssertEqual(state(false), "Link not opened in an AI app yet. Its chat part couldn't be checked")
    }

    func testAnAIAppEndedAtTheGatewayIsForgottenHere() async throws {
        let world = World()
        _ = try await world.create()
        var ended = Self.connection("inv-ai-1", label: "Nike")
        ended["ended_ms"] = 2
        ended["end_reason"] = "idle"
        world.setConnections([ended])
        let listed = try await world.links.list()
        XCTAssertEqual(listed, [])
        await world.links.cleaning?.value
        try assertNothingLeft(world)
        XCTAssertFalse(world.steps.contains { $0.hasPrefix("remove connection") }, "it names its app in the chat")
        let known = await world.links.isSignedIn(), unknown = await world.signedOutLinks().isSignedIn()
        XCTAssertEqual([known, unknown], [true, false])
        let signedOut = try await world.signedOutLinks().list()
        XCTAssertEqual(signedOut, [])
    }

    func testUnreadableRecordsAreAnErrorWhenSignedOut() async throws {
        struct Unreadable: ShareRecordStore {
            func loadShareRecords() throws -> [ShareRecord] { throw CocoaError(.fileReadCorruptFile) }
            func saveShareRecords(_ records: [ShareRecord]) throws {}
        }
        let (_, gateway, _) = makeGatewaySession()
        let links = ShareLinks(
            coordinator: McpConnectCoordinator(gateway: gateway, machineTimeout: 2),
            session: makeStubSession(store: InMemoryAccountTokenStore(refreshToken: nil)), store: Unreadable(),
            machines: { [] })
        do {
            let listed = try await links.list()
            XCTFail("listed \(listed.count) shares")
        } catch {}
    }

    func testCancellingARecordedLinkNobodyOpenedEndsBothParts() {
        let link = SharedLink(id: "l1", name: "Ada", open: false, known: true, guestInviteID: "i1", recorded: true)
        let sharers = Sharer.group(chats: [], invites: [Self.invite("i1", "Ada")], links: [link], nowMs: 10)
        XCTAssertEqual(sharers.map(\.hasAccess), [false])
        XCTAssertEqual(ShareEnding.of(sharers[0].unopened[0]).map(\.what), ["the AI app part", "the chat link"])
        XCTAssertTrue(sharers[0].unopened[0].state.hasPrefix("Link not opened in the browser yet. Sign in"))
    }

    func testAPartThatCouldNotBeLookedForIsSaidToBeLeft() async {
        let missed = ShareEnding.Missed(apps: "gateway down", chats: "Work Mac: offline")
        let chatOnly = UnopenedLink(invite: Self.invite("i1", "Ada"), app: nil, halfUsed: false)
        let appOnly = UnopenedLink(invite: nil, app: Self.link("l1", "Ada", open: true, chat: "i1"), halfUsed: true)
        for (link, left) in [(chatOnly, "Couldn't stop its AI app part, if it has one: gateway down"),
                             (appOnly, "Couldn't stop its chat part, if it is still open: Work Mac: offline")] {
            let failures = await ShareEnding.run(ShareEnding.of(link, missed: missed), describe: McpConnectModel.describeError) {
                if case .unchecked(let reason) = $0 { throw McpGatewayError.message(reason) }
            }
            XCTAssertEqual(failures, [left])
            XCTAssertEqual(ShareEnding.of(link).count, 1, "nothing missed, nothing said")
        }
    }

    func testListIsEmptyWithoutAnAccountOrOnAnOlderGateway() async throws {
        let signedOut = try await World(signedIn: false).links.list()
        XCTAssertEqual(signedOut, [])
        let older = World()
        older.fail("GET", .error(404, "not_found"))
        let listed = try await older.links.list()
        XCTAssertEqual(listed, [])
        let down = World()
        down.fail("GET", .error(503, "down"))
        do {
            _ = try await down.links.list()
            XCTFail("a gateway that is down must not read as nobody")
        } catch {}
    }

    func testAnExpiredLinkLosesItsGrantWithTheNextList() async throws {
        let world = World()
        _ = try await world.create()
        XCTAssertEqual(world.machine.activeGrantCount, 1)

        // Just made: a draft the list leaves out is not over.
        _ = try await world.links.list()
        await world.links.cleaning?.value
        XCTAssertEqual(world.machine.activeGrantCount, 1)

        world.setConnections([Self.connection("inv-ai-1", grant: "grant-host-1-1", client: "", ended: "expired_unredeemed")])
        let listed = try await world.links.list()
        XCTAssertEqual(listed, [])
        await world.links.cleaning?.value
        try assertNothingLeft(world)

        // The gateway forgot it altogether.
        let forgotten = World()
        _ = try await forgotten.create()
        forgotten.now += 21 * 60
        _ = try await forgotten.links.list()
        await forgotten.links.cleaning?.value
        try assertNothingLeft(forgotten)
    }

    func testAnExpiredLinkOnAMachineOutOfReachIsTriedAgain() async throws {
        let world = World()
        _ = try await world.create()
        world.now += 21 * 60
        world.machine.offline = true
        _ = try await world.links.list()
        await world.links.cleaning?.value
        XCTAssertEqual(try world.store.loadShareRecords().count, 1)
        world.machine.offline = false
        _ = try await world.links.list()
        await world.links.cleaning?.value
        try assertNothingLeft(world)
    }

    // MARK: - Stopping

    func testStopWithdrawsTheLinkThenTheGrantThenTheConnection() async throws {
        let world = World()
        _ = try await world.create()
        try await world.links.stop(id: "inv-ai-1", machines: [])
        XCTAssertEqual(Array(world.steps.suffix(2)), ["DELETE invite, 1 grants", "remove connection, 0 grants"])
        try assertNothingLeft(world)
    }

    func testStopKeepsTheShareWhenItsMachineIsOutOfReach() async throws {
        let world = World()
        _ = try await world.create()
        world.machine.offline = true
        let listed = [McpConnectionMachine(hostID: "host-1", machineLabel: "Work Mac", grantID: "grant-host-1-1", agentCount: 1)]
        do {
            try await world.links.stop(id: "inv-ai-1", machines: listed)
            XCTFail("a grant that still works must not read as stopped")
        } catch {
            XCTAssertTrue(McpConnectModel.describeError(error).contains("Work Mac"))
        }
        XCTAssertEqual(try world.store.loadShareRecords().count, 1)
        XCTAssertFalse(world.steps.contains { $0.hasPrefix("remove connection") })
    }

    func testStoppingAPersonEndsTheRestWhenOnePartFails() async {
        let sharer = Sharer.group(
            chats: [Self.chat("Nike", on: "Work Mac", seen: 5)],
            invites: [Self.invite("i1", "Nike")],
            links: [Self.link("a1", "Nike"), Self.link("a2", "Nike", known: false)], nowMs: 10)[0]
        XCTAssertEqual(sharer.untiedApps.map(\.id), ["a2"])
        XCTAssertEqual(ShareEnding.all(of: sharer).count, 3, "an app that may be the owner's own is left out")

        var ended: [String] = []
        let failures = await ShareEnding.run(ShareEnding.all(of: sharer, ticked: ["a2"]), describe: { _ in "offline" }) { target in
            switch target {
            case .app(let app):
                ended.append(app.id)
                if app.id == "a1" { throw URLError(.timedOut) }
            case .invite(let invite): ended.append(invite.invite.inviteID)
            case .chat(let chat): ended.append(chat.machine.label)
            case .unchecked(let reason): ended.append(reason)
            }
        }
        XCTAssertEqual(ended, ["i1", "a1", "a2", "Work Mac"])
        XCTAssertEqual(failures, ["Couldn't stop AI app (Claude): offline"])
    }

    // MARK: - By person

    private static func chat(_ name: String, on machine: String, seen: UInt64?) -> SharedChat {
        let guest = GuestRecord(guestID: "g-\(name)-\(machine)", name: name, fingerprint: "f-\(name)", grant: nil, lastSeenMs: seen)
        return SharedChat(person: GuestListing(guests: [guest]).people[0], machine: GuestMachine(alias: machine, label: machine))
    }

    private static func invite(_ id: String, _ name: String) -> SharedInvite {
        SharedInvite(invite: GuestInviteRecord(inviteID: id, name: name, grant: nil, createdMs: 1, expiresMs: 100),
                     machine: GuestMachine(alias: nil, label: "Work Mac"))
    }

    private static func link(_ id: String, _ name: String, open: Bool = false, known: Bool = true, chat: String? = nil,
                             expires: Int64? = nil, used: Int64 = 0) -> SharedLink {
        SharedLink(id: id, name: name, open: open, known: known, clientName: open ? "" : "Claude",
                   guestInviteID: chat, createdMs: 1, expiresMs: expires, lastUsedMs: used)
    }

    func testSharesAreGroupedByPersonLastUsedFirst() {
        let sharers = Sharer.group(
            chats: [Self.chat("sam", on: "Work Mac", seen: 3), Self.chat("Nike", on: "Work Mac", seen: 5),
                    Self.chat("sam", on: "Garden Pi", seen: 4)],
            invites: [Self.invite("i-new", "Ada"), Self.invite("i-half", "sam")],
            links: [
                Self.link("l-new", "Ada", open: true, chat: "i-new", expires: 100),
                Self.link("l-half", "sam", chat: "i-half", used: 9),
                Self.link("l-app", "Nike", open: true, chat: "gone", expires: 100),
                Self.link("l-over", "Nike", open: true, expires: 5),
                Self.link("own", "My laptop", known: false),
            ], nowMs: 10)
        XCTAssertEqual(sharers.map(\.name), ["sam", "Nike", "Ada"], "the owner's own app is nobody's share")
        XCTAssertEqual(sharers[0].chats.count, 2)
        XCTAssertEqual(sharers[0].ways, "Chat · AI app (Claude)")
        XCTAssertEqual(sharers[0].unopened.map(\.state), ["Link not opened in the browser yet"])
        XCTAssertEqual(sharers[1].unopened.map(\.state), ["Link not opened in an AI app yet"])
        XCTAssertEqual(sharers[2].unopened.map(\.state), ["Link not opened yet"])
        XCTAssertFalse(sharers[2].hasAccess)
        XCTAssertEqual(ShareEnding.of(sharers[2].unopened[0]).map(\.what), ["the AI app part", "the chat link"])
    }

    // MARK: - The address

    func testOnlyShortChatCodesAreJoined() {
        XCTAssertEqual(ShareLinkURL.chatCode("https://guest.herdrup.app/i#\(Self.code)"), Self.code)
        XCTAssertEqual(ShareLinkURL.chatCode(Self.chatURL), Self.code)
        XCTAssertNil(ShareLinkURL.chatCode("https://evil.example/i/\(Self.code)"))
        XCTAssertNil(ShareLinkURL.chatCode("https://guest.herdrup.app/i/\(Self.code)x"))
        XCTAssertFalse(ShareLinkURL.isInvite("https://evil.example/i/\(Self.secret)/mcp"))
        XCTAssertFalse(ShareLinkURL.isInvite("https://mcp.herdrup.app/i/short/mcp"))
    }
}
