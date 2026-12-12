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

    // MARK: - F2: a send keeps the member it started with

    /// Send to api with a file still uploading, then pick worker in the pane header before
    /// delivery: the switch is refused, and every post of the batch still goes to api.
    func testSwitchingMembersDuringASendIsRefusedAndTheSendKeepsItsMember() {
        var scope = GuestFolderComposerScope(active: Self.api)
        let destination = scope.beginSend()

        XCTAssertNil(scope.switchTo(Self.worker, draft: "", stagedFiles: 1), "no switch while a send is out")
        XCTAssertEqual(scope.refusal(stagedFiles: 1), .sending(Self.api))
        XCTAssertEqual(scope.active, Self.api, "the pane still targets api")
        XCTAssertEqual(destination, Self.api)
        XCTAssertEqual(scope.sending, Self.api, "attachment posts, the prompt and a retry go to api")

        scope.endSend()
        XCTAssertNil(scope.sending)
        XCTAssertNil(scope.switchTo(Self.worker, draft: "", stagedFiles: 1), "files staged for api hold the switch")
        XCTAssertEqual(scope.refusal(stagedFiles: 1), .stagedFiles(Self.api))
        XCTAssertEqual(scope.active, Self.api)
        XCTAssertEqual(scope.switchTo(Self.worker, draft: "", stagedFiles: 0), "")
        XCTAssertEqual(scope.active, Self.worker)
    }

    /// Unsent text belongs to the member it was typed for.
    func testEachMemberKeepsItsOwnUnsentText() {
        var scope = GuestFolderComposerScope(active: Self.api)
        XCTAssertEqual(scope.switchTo(Self.worker, draft: "for api", stagedFiles: 0), "", "worker starts empty")
        XCTAssertEqual(scope.switchTo(Self.api, draft: "for worker", stagedFiles: 0), "for api")
        XCTAssertEqual(scope.switchTo(Self.worker, draft: "", stagedFiles: 0), "for worker")
        XCTAssertNil(scope.switchTo(Self.worker, draft: "x", stagedFiles: 0), "already active: nothing changes")
    }

    // MARK: - F3: the Gram recipient never changes silently

    /// The guest picked api; the owner moved api out while worker remains. Send must throw
    /// `.left(api)` (the draft stays) rather than post to worker.
    func testARecipientThatLeftThrowsInsteadOfPostingToAnotherMember() {
        let live = ["worker"]
        let shown = GuestFolderRecipient.resolve(picked: "api", live: live, latestSender: "worker")
        XCTAssertEqual(shown, .gone("api"), "the composer keeps showing api, marked gone")
        XCTAssertEqual(shown.name, "api")

        var posted: [String] = []
        XCTAssertThrowsError(try {
            let recipient = try GuestFolderRecipient.validate(shown.name, live: live, folder: "Research")
            posted.append(recipient)
        }()) { error in
            XCTAssertEqual(error as? GuestFolderRecipientError, .left(member: "api", folder: "Research"))
        }
        XCTAssertEqual(posted, [], "no gram.post to worker")

        XCTAssertThrowsError(try GuestFolderRecipient.validate(nil, live: live, folder: "Research")) { error in
            XCTAssertEqual(error as? GuestFolderRecipientError, .unchosen(folder: "Research"))
        }
        XCTAssertEqual(try GuestFolderRecipient.validate("worker", live: live, folder: "Research"), "worker")
    }

    // MARK: - F5: a push opens only the member it is about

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

    /// The push's target decides; its name is used only when the push names no target.
    func testAPushMatchesByTargetFirstThenByName() throws {
        let worker = try Self.agent(["terminal_id": "t-worker", "name": "worker"])
        let renamed = try Self.agent(["terminal_id": "t-api", "name": "api-v2"])
        let otherAPI = try Self.agent(["terminal_id": "t-api-new", "name": "api"])
        let route = GuestPushRoute(hostID: "h", guestID: "g", kind: .status, target: "t-api", agentName: "api")
        XCTAssertEqual(route.folderMember(in: [worker, otherAPI, renamed])?.terminalID, "t-api")
        XCTAssertNil(route.folderMember(in: [worker, otherAPI]), "a supplied target is not traded for a name match")

        let byName = GuestPushRoute(hostID: "h", guestID: "g", kind: .gram, agentName: "api")
        XCTAssertEqual(byName.folderMember(in: [worker, otherAPI])?.terminalID, "t-api-new")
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
