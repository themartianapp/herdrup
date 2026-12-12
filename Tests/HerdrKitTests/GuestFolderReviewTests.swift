import Foundation
import XCTest
@testable import HerdrKit

/// Post-merge review of PR #1257 (folder shares): each test drives one finding's trigger
/// through the production type and asserts the safe outcome.
final class GuestFolderReviewTests: XCTestCase {
    private static let api = GuestFolderMember(target: "t-api", name: "api")
    private static let worker = GuestFolderMember(target: "t-worker", name: "worker")

    private static func agent(_ fields: [String: Any]) throws -> AgentInfo {
        var object: [String: Any] = ["pane_id": "", "agent": "claude", "agent_status": "idle"]
        object.merge(fields) { _, new in new }
        return try JSONDecoder().decode(AgentInfo.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func folderShare() -> GuestAccess {
        let endpoint = RelayEndpoint(relay: URL(string: "https://guest.herdrup.app")!,
                                     hostID: "AAAAAAAAAAAAAAAAAAAAAA", hostPublicKey: Data(repeating: 1, count: 32))
        return GuestAccess(guestID: "g1", guestName: "bob", machineLabel: "Studio", ownerName: "Jerry",
                           agentName: "", agentTarget: "", endpoint: endpoint, acceptedAt: Date(timeIntervalSince1970: 0),
                           folderID: "f-research", folderName: "Research")
    }

    // MARK: - A: a folder pane writes only to its terminal

    /// The pane shows api (t-api). While a file uploads, the owner moves api out and names
    /// another terminal "api": every attachment post and the prompt still name t-api, which
    /// the host refuses (the draft and files stay), never the new "api".
    func testAFolderPanePostsToItsTerminalWhenAnotherTerminalTakesItsName() throws {
        let pane = Self.folderShare().forFolderMember(Self.api)
        let impostor = try Self.agent(["terminal_id": "t-new", "name": "api"])
        XCTAssertEqual(pane.gramPostRecipient(listed: impostor), "t-api", "attachment posts name the terminal")
        XCTAssertEqual(pane.gramPostRecipient(listed: nil), "t-api")
        XCTAssertFalse(pane.isSharedAgent(impostor), "the pane never adopts the new terminal")
        XCTAssertEqual(pane.agentTarget, "t-api", "the prompt goes to the terminal")

        let renamed = try Self.agent(["terminal_id": "t-api", "name": "api-v2"])
        XCTAssertEqual(pane.gramPostRecipient(listed: renamed), "t-api", "a rename does not move the post")
    }

    // MARK: - A: the Gram recipient is a terminal

    /// The guest drafted to api (t-api); the owner moved api out and named another terminal
    /// "api". The composer shows api gone with Send off, and a send throws `.left` rather than
    /// post to the new "api" or to worker. A rename keeps the recipient.
    func testAComposerRecipientIsItsTerminalNotItsName() throws {
        let newAPI = GuestFolderMember(target: "t-new", name: "api")
        let live = [newAPI, Self.worker]
        let shown = GuestFolderRecipient.resolve(picked: Self.api, live: live)
        XCTAssertEqual(shown, .gone(Self.api), "the composer keeps showing api, marked gone")
        XCTAssertNil(shown.sendable, "Send is off")
        XCTAssertEqual(shown.problem(folder: "Research"), "api is no longer in folder Research. Choose another agent.")

        var posted: [String] = []
        XCTAssertThrowsError(try {
            posted.append(try GuestFolderRecipient.validate(Self.api, live: live, folder: "Research").target)
        }()) { error in
            XCTAssertEqual(error as? GuestFolderRecipientError, .left(member: "api", folder: "Research"))
        }
        XCTAssertEqual(posted, [], "no gram.post to t-new or worker")

        let renamed = GuestFolderMember(target: "t-api", name: "api-v2")
        XCTAssertEqual(GuestFolderRecipient.resolve(picked: Self.api, live: [renamed, Self.worker]).sendable, renamed)
        XCTAssertEqual(try GuestFolderRecipient.validate(Self.api, live: [renamed], folder: "Research").target, "t-api")

        XCTAssertThrowsError(try GuestFolderRecipient.validate(nil, live: live, folder: "Research")) { error in
            XCTAssertEqual(error as? GuestFolderRecipientError, .unchosen(folder: "Research"))
        }
        let none = GuestFolderRecipient.resolve(picked: nil, live: [])
        XCTAssertNil(none.sendable)
        XCTAssertEqual(none.problem(folder: "Research"), "There are no live agents in folder Research to send to.")
    }

    // MARK: - C: a notification opens only the member it is about

    /// A status push for api after api left the folder: worker is never opened.
    func testAPushForAMemberThatLeftMatchesNoOtherMember() throws {
        let worker = try Self.agent(["terminal_id": "t-worker", "name": "worker"])
        let route = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                   target: "t-api", agentName: "api")
        XCTAssertNil(route.folderMember(in: [worker]), "the guest stays on the folder list")

        let byNameOnly = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                        agentName: "api")
        XCTAssertNil(byNameOnly.folderMember(in: [worker]))
        XCTAssertNil(GuestPushRoute(hostID: "h", guestID: "g", kind: .status).folderMember(in: [worker]))
    }

    /// A push matches by terminal only: never a terminal that now carries its name.
    func testAPushMatchesByTerminalOnly() throws {
        let worker = try Self.agent(["terminal_id": "t-worker", "name": "worker"])
        let renamed = try Self.agent(["terminal_id": "t-api", "name": "api-v2"])
        let otherAPI = try Self.agent(["terminal_id": "t-api-new", "name": "api"])
        let route = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                   target: "t-api", agentName: "api")
        XCTAssertEqual(route.folderMember(in: [worker, otherAPI, renamed])?.terminalID, "t-api")
        XCTAssertNil(route.folderMember(in: [worker, otherAPI]), "a supplied target is not traded for a name match")
        let byName = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                    agentName: "api")
        XCTAssertNil(byName.folderMember(in: [worker, otherAPI]), "a push without a terminal opens nothing")
    }

    /// The guest is reading worker's pane when api's notification is tapped (warm app): the
    /// worker pane closes at once, and api opens as a new pane once a roster asked for after
    /// the tap lists t-api. A second tap for api opens another new pane.
    func testANotificationReplacesTheWarmPaneWithTheNotifiedTerminal() throws {
        let workerAgent = try Self.agent(["terminal_id": "t-worker", "name": "worker"])
        let apiAgent = try Self.agent(["terminal_id": "t-api", "name": "api"])
        let route = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                   target: "t-api", agentName: "api")
        var nav = GuestFolderNavigation()
        nav.open(Self.worker)
        let warm = nav.paneIdentity

        nav.notificationTapped(route)
        let asked = nav.pendingRoute
        XCTAssertNil(nav.open, "the worker pane closes at once")
        XCTAssertNil(nav.rosterLanded([workerAgent, apiAgent], askedFor: nil, deleted: false),
                     "a roster asked for before the tap decides nothing")
        XCTAssertEqual(nav.rosterLanded([workerAgent, apiAgent], askedFor: asked, deleted: false), .opened(Self.api))
        XCTAssertEqual(nav.open, Self.api)
        XCTAssertNotEqual(nav.paneIdentity, warm)

        let first = nav.paneIdentity
        nav.notificationTapped(route)
        XCTAssertEqual(nav.rosterLanded([apiAgent], askedFor: nav.pendingRoute, deleted: false), .opened(Self.api))
        XCTAssertNotEqual(nav.paneIdentity, first, "the same member reopens as a new pane")
    }

    /// api's notification is tapped while worker's pane is open, but api left (another
    /// terminal now carries its name), or the folder was deleted: the folder list shows.
    func testANotificationForAMemberNotListedShowsTheFolderList() throws {
        let workerAgent = try Self.agent(["terminal_id": "t-worker", "name": "worker"])
        let newAPI = try Self.agent(["terminal_id": "t-new", "name": "api"])
        let route = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                   target: "t-api", agentName: "api")
        var nav = GuestFolderNavigation()
        nav.open(Self.worker)
        nav.notificationTapped(route)
        let asked = nav.pendingRoute
        XCTAssertEqual(nav.rosterLanded([workerAgent, newAPI], askedFor: asked, deleted: false), .list)
        XCTAssertNil(nav.open)
        XCTAssertNil(nav.paneIdentity)
        XCTAssertNil(nav.rosterLanded([workerAgent, newAPI], askedFor: asked, deleted: false), "the route is spent")

        let apiAgent = try Self.agent(["terminal_id": "t-api", "name": "api"])
        nav.open(Self.worker)
        nav.notificationTapped(route)
        XCTAssertEqual(nav.rosterLanded([apiAgent], askedFor: nav.pendingRoute, deleted: true), .list)
        XCTAssertNil(nav.open)
    }

    /// PR #1258 review (G4): a roster asked for after a notification tap lands after the guest
    /// opened worker by hand, or after a second tap for the same member: the guest's newer
    /// choice stands and the older tap opens nothing.
    func testANotificationNeverOverridesANewerSelection() throws {
        let workerAgent = try Self.agent(["terminal_id": "t-worker", "name": "worker"])
        let apiAgent = try Self.agent(["terminal_id": "t-api", "name": "api"])
        let route = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, folderID: "f-research",
                                   target: "t-api", agentName: "api")
        var nav = GuestFolderNavigation()
        nav.notificationTapped(route)
        let asked = nav.pendingRoute
        nav.open(Self.worker)
        XCTAssertNil(nav.rosterLanded([workerAgent, apiAgent], askedFor: asked, deleted: false))
        XCTAssertEqual(nav.open, Self.worker, "the manual pick stays open")

        nav.notificationTapped(route)
        let first = nav.pendingRoute
        nav.close()
        nav.notificationTapped(route)
        let second = nav.pendingRoute
        XCTAssertNil(nav.rosterLanded([workerAgent, apiAgent], askedFor: first, deleted: false),
                     "a roster asked for before the second tap decides nothing")
        XCTAssertEqual(nav.rosterLanded([workerAgent, apiAgent], askedFor: second, deleted: false), .opened(Self.api))
    }

    // MARK: - F7: folder names with joined emoji

    private static func folderInvite(name: String) -> String {
        let fields: [String: Any] = [
            "v": 1,
            "relay": "https://guest.herdrup.app",
            "host_id": Base64URL.encode(Data(repeating: 0x11, count: 16)),
            "host_pub": Base64URL.encode(Data(repeating: 0x22, count: 32)),
            "invite_id": Base64URL.encode(Data(repeating: 0x33, count: 16)),
            "secret": Base64URL.encode(Data(repeating: 0x44, count: 32)),
            "machine_label": "Jerry's Mac Studio",
            "owner_name": "Jerry",
            "folder_id": "f-dev",
            "folder_name": name,
            "guest_name": "plotarmordev",
            "expires_unix": 1_790_086_400,
        ]
        // A dictionary of strings and integers always serializes.
        let payload = Base64URL.encode(try! JSONSerialization.data(withJSONObject: fields))
        return "herdrup://guest-invite#\(payload)"
    }

    /// An invite for folder "👩‍💻 Dev" (U+200D joiner) opens; a name with BEL (U+0007) does not.
    func testAFolderInviteNamedWithAJoinedEmojiParsesAndAControlCharacterIsRejected() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let invite = try GuestInvite.parse(Self.folderInvite(name: "👩‍💻 Dev"), now: now)
        XCTAssertEqual(invite.folderName, "👩‍💻 Dev")
        XCTAssertTrue(invite.isFolder)

        XCTAssertThrowsError(try GuestInvite.parse(Self.folderInvite(name: "Dev\u{07}"), now: now)) { error in
            XCTAssertEqual(error as? GuestInvite.Failure, .malformed("folder_name"))
        }
    }

    /// The hello's folder name and agent name follow the same rule.
    func testHelloLabelsKeepJoinedEmojiAndDropControlCharacters() {
        let dev = GuestFolderInfo(helloReply: ["folder": ["id": "f-dev", "name": "👩‍💻 Dev"]])
        XCTAssertEqual(dev?.name, "👩‍💻 Dev")
        let bell = GuestFolderInfo(helloReply: ["folder": ["id": "f-dev", "name": "Dev\u{07}"]])
        XCTAssertEqual(bell?.id, "f-dev")
        XCTAssertEqual(bell?.name, "", "an invalid name leaves the folder unnamed")
        XCTAssertNil(GuestFolderInfo(helloReply: ["folder": ["id": "f\u{07}"]]))

        XCTAssertEqual(GuestAgentBinding.validName("👩‍💻 api"), "👩‍💻 api")
        XCTAssertEqual(GuestAgentBinding.validName("🏴󠁧󠁢󠁳󠁣󠁴󠁿 api"), "🏴󠁧󠁢󠁳󠁣󠁴󠁿 api", "tag characters (Cf) are display text")
        XCTAssertNil(GuestAgentBinding.validName("api\u{07}"))
    }

    /// An owner folder name keeps a joined emoji whole, never split by the 64-scalar limit.
    func testAnOwnerFolderNameKeepsJoinedEmojiWholeWithinTheScalarLimit() {
        XCTAssertEqual(AgentGroupsDocument.folderName("  👩‍💻 Dev  "), "👩‍💻 Dev")
        XCTAssertEqual(AgentGroupsDocument.folderName("Dev\u{07}"), "Dev")
        let long = String(repeating: "a", count: 62) + "👩‍💻"
        XCTAssertEqual(AgentGroupsDocument.folderName(long), String(repeating: "a", count: 62),
                       "the emoji's 3 scalars would pass 64: dropped whole")
        let fitted = AgentGroupsDocument.folderName(String(repeating: "a", count: 61) + "👩‍💻")
        XCTAssertEqual(fitted?.unicodeScalars.count, 64)
        XCTAssertNotNil(fitted.flatMap { GuestFolderInfo(helloReply: ["folder": ["id": "f", "name": $0]]) })
    }

    // MARK: - F8: the share sheet counts only what the guest will see

    /// Share Research while api is live and bench is archived but still filed there.
    func testGuestVisibleMembersExcludeArchivedRemoteDeadAndMovingAgents() throws {
        let api = try Self.agent(["pane_id": "w1:p1", "terminal_id": "t-api", "name": "api"])
        let bench = try Self.agent(["terminal_id": "t-bench", "name": "bench", "archived": ["at": "2026-12-01T00:00:00Z"]])
        let peer = try Self.agent(["pane_id": "studio/w1:p2", "terminal_id": "t-peer", "name": "peer",
                                   "machine_id": "studio"])
        let moving = try Self.agent([
            "pane_id": "w1:p3", "terminal_id": "t-moving", "name": "moving",
            "session_transfer": ["id": "transfer-1", "source": "claude", "target": "codex", "phase": "preparing",
                                 "message_count": 3,
                                 "omissions": ["tool_records": 0, "reasoning_records": 0, "system_records": 0,
                                               "attachment_records": 0, "metadata_records": 0,
                                               "unsupported_blocks": 0, "sidechain_records": 0]],
        ])
        XCTAssertNotNil(moving.sessionTransfer, "fixture: the transfer decodes")
        let gone = try Self.agent(["pane_id": "w1:p4", "terminal_id": "t-gone", "name": "gone"])
        let folder = AgentFolder(id: "f-research", name: "Research", order: 0,
                                 members: ["bench", "api", "peer", "moving", "gone", "unknown"])
        let rows = AgentList(agents: [api, bench, peer, moving, gone], livePaneIDs: ["w1:p1", "studio/w1:p2", "w1:p3"])
        let summaryMembers = rows.rows + rows.archived

        let visible = folder.guestVisibleMembers(in: summaryMembers)
        XCTAssertEqual(visible, ["api"], "count and names come from one snapshot")
        XCTAssertEqual(visible.count, 1)
        XCTAssertFalse(visible.contains("bench"), "archived bench is not live access")

        XCTAssertEqual(folder.guestVisibleMembers(in: [AgentRow(info: bench, isLive: true)]), [],
                       "archived is excluded even when a row reports it live")
    }
}
