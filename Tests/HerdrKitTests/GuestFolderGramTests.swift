import Foundation
import XCTest
@testable import HerdrKit

/// PR #1258 review round 2: the guest's folder Gram fails safe. Every folder refresh lists
/// the roster before rows (G1), a draft's destination is pinned (G2), and Reply on a folder
/// row never picks a member by name (G3). Each test drives the review's trigger through the
/// production types.
@MainActor
final class GuestFolderGramTests: XCTestCase {
    /// A folder host that answers by method: `agent.list`, the newest `gram.list` page, or an
    /// older one (`before_id`), each from its own queue. `hold(_:)` holds the next call of a
    /// kind until `release(_:)`.
    private final class FolderHost: HerdrTransport, @unchecked Sendable {
        enum Kind: Hashable { case agentList, head, page }

        private let lock = NSLock()
        private var replies: [Kind: [String]]
        private var started: [Kind: Int] = [:]
        private var holding: Set<Kind> = []
        private var waiting: [Kind: CheckedContinuation<Void, Never>] = [:]
        private var released: Set<Kind> = []

        init(_ replies: [Kind: [String]]) { self.replies = replies }

        func calls(_ kind: Kind) -> Int { lock.withLock { started[kind, default: 0] } }
        func hold(_ kind: Kind) { _ = lock.withLock { holding.insert(kind) } }
        func release(_ kind: Kind) {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released.insert(kind)
                return waiting.removeValue(forKey: kind)
            }
            continuation?.resume()
        }

        func roundTrip(_ requestLine: String) async throws -> String {
            let object = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            let params = object?["params"] as? [String: Any]
            let kind: Kind = switch object?["method"] as? String {
            case "agent.list": .agentList
            case "gram.list": params?["before_id"] is String ? .page : .head
            default: throw URLError(.unsupportedURL)
            }
            let (line, held) = lock.withLock { () -> (String, Bool) in
                started[kind, default: 0] += 1
                let held = holding.remove(kind) != nil
                // An unscripted call fails like the host would, rather than crash the run.
                let next = replies[kind]?.isEmpty == false ? replies[kind]?.removeFirst() : nil
                return (next ?? GuestFolderGramTests.failure, held)
            }
            if held {
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { () -> Bool in
                        if released.remove(kind) != nil { return true }
                        waiting[kind] = continuation
                        return false
                    }
                    if ready { continuation.resume() }
                }
            }
            return line.replacingOccurrences(of: "$ID", with: object?["id"] as? String ?? "x")
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private static let failure = #"{"id":"$ID","error":{"code":"internal","message":"transient"}}"#

    private static func roster(_ members: [(terminal: String, name: String)]) -> String {
        let agents = members.enumerated().map { index, member in
            #"{"terminal_id":"\#(member.terminal)","pane_id":"w1:p\#(index + 1)","name":"\#(member.name)","agent":"omp","agent_status":"idle"}"#
        }
        return #"{"id":"$ID","result":{"type":"agent_list","agents":[\#(agents.joined(separator: ","))],"folder":{"id":"f-r","name":"Research","deleted":false}}}"#
    }

    private static func page(_ items: [(id: String, from: String, ms: Int)], hasMore: Bool) -> String {
        let messages = items.map {
            #"{"id":"\#($0.id)","direction":"agent_to_owner","from":"\#($0.from)","text":"\#($0.id)","created_unix_ms":\#($0.ms),"read":true}"#
        }
        return #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":\#(hasMore),"messages":[\#(messages.joined(separator: ","))]}}"#
    }

    private static let both = roster([("t-api", "api"), ("t-worker", "worker")])
    private static let workerOnly = roster([("t-worker", "worker")])

    private func waitUntil(_ host: FolderHost, _ kind: FolderHost.Kind, started count: Int) async {
        for _ in 0..<500 where host.calls(kind) < count {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(host.calls(kind), count)
    }

    // MARK: - G1: one refresh, roster first

    /// P1 (removed member's history): api is moved out of Research, then a refresh runs
    /// while the Gram store is unavailable. The refresh lists the roster first, so api's
    /// rows go even though the newest page fails.
    func testARefreshAfterAMemberLeftRetiresItsRowsWhenThePageFails() async {
        let host = FolderHost([
            .agentList: [Self.both, Self.workerOnly],
            .head: [Self.page([("m2", "api", 900), ("m1", "worker", 800)], hasMore: false), Self.failure],
        ])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed(folder: true)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m2", "m1"])

        await feed.refresh(client: client)
        XCTAssertEqual(host.calls(.agentList), 2, "every folder refresh lists the roster")
        XCTAssertFalse(feed.messages.contains { $0.from == "api" }, "api's history is not kept")
        XCTAssertNotNil(feed.lastError)
    }

    /// A folder refresh whose `agent.list` fails cannot tell who is still a member: every
    /// held row goes, the error shows, and no page is asked for.
    func testARefreshWhoseListingFailsRetiresEveryRow() async {
        let host = FolderHost([
            .agentList: [Self.both, Self.failure],
            .head: [Self.page([("m2", "api", 900), ("m1", "worker", 800)], hasMore: true)],
        ])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed(folder: true)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.count, 2)

        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages, [])
        XCTAssertFalse(feed.hasMore)
        XCTAssertNotNil(feed.lastError, "the failure shows")
        XCTAssertTrue(feed.loaded, "the error is the answer, not a spinner")
        XCTAssertEqual(host.calls(.head), 1, "no page without a roster")
    }

    /// P1 (removed member's history, second trigger): an older page asked before a refresh
    /// lands after it, and the refresh kept the same boundary row. The page is not appended:
    /// a refresh retires every reply asked before it, whatever its cursor.
    func testAnOlderPageHeldAcrossARefreshWithTheSameCursorIsDropped() async throws {
        let head = Self.page([("m4", "worker", 1000), ("m3", "worker", 990)], hasMore: true)
        let host = FolderHost([
            .agentList: [Self.both, Self.workerOnly],
            .head: [head, head],
            .page: [Self.page([("m2", "api", 900), ("m1", "worker", 800)], hasMore: false)],
        ])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed(folder: true)
        await feed.refresh(client: client)

        host.hold(.page)
        let paging = Task { try await feed.loadMore(client: client) }
        await waitUntil(host, .page, started: 1)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m4", "m3"], "the boundary row is unchanged")
        host.release(.page)
        try await paging.value
        XCTAssertEqual(feed.messages.map(\.id), ["m4", "m3"], "api's older row is not re-appended")
    }

    /// P1 (first member stays unsendable): the folder was empty when first listed; its first
    /// member appears before the next refresh. That refresh lists the roster again, so the
    /// composer has a member to send to.
    func testAnEmptyRosterIsListedAgainOnTheNextRefresh() async {
        let host = FolderHost([
            .agentList: [Self.roster([]), Self.roster([("t-api", "api")])],
            .head: [Self.page([], hasMore: false), Self.page([], hasMore: false)],
        ])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed(folder: true)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.folderMembers ?? [], [])

        await feed.refresh(client: client)
        XCTAssertEqual(feed.folderMembers, [GuestFolderMember(target: "t-api", name: "api")],
                       "the empty roster was not final")
    }

    // MARK: - G2: the draft's destination is pinned

    private static let api = GuestFolderMember(target: "t-api", name: "api")
    private static let worker = GuestFolderMember(target: "t-worker", name: "worker")

    private static func context(default grant: String, members: [GuestFolderMember] = [api, worker])
        -> GuestGramComposerContext {
        GuestGramComposerContext(grants: ["agent-share", "folder"], defaultGrant: grant,
                                 isFolder: { $0 == "folder" }, members: { $0 == "folder" ? members : [] })
    }

    /// P1 (incoming Gram retargets a draft): the guest drafts to api in the folder share; a
    /// newer Gram from another share moves the feed's default. Send still goes to the
    /// folder's api, by terminal.
    func testANewerGramFromAnotherShareDoesNotRetargetADraft() {
        var composer = GuestGramComposer()
        composer.pickMember(Self.api, in: "folder")
        composer.draftChanged(isEmpty: false, Self.context(default: "folder"))

        let moved = Self.context(default: "agent-share")
        XCTAssertEqual(composer.recipient(moved).destination, GuestGramDestination(grant: "folder", member: Self.api))

        var unpicked = GuestGramComposer()
        unpicked.draftChanged(isEmpty: false, Self.context(default: "folder", members: [Self.api]))
        XCTAssertEqual(unpicked.recipient(moved).destination, GuestGramDestination(grant: "folder", member: Self.api),
                       "a draft begun on the default keeps the share and member it showed")
    }

    /// The pin changes only by the guest: a pick moves it, clearing the draft releases it.
    func testAPinnedDestinationChangesOnlyByPickOrClearing() {
        var composer = GuestGramComposer()
        composer.draftChanged(isEmpty: false, Self.context(default: "agent-share"))
        XCTAssertEqual(composer.recipient(Self.context(default: "folder")).grant, "agent-share")

        composer.pickMember(Self.worker, in: "folder")
        XCTAssertEqual(composer.recipient(Self.context(default: "agent-share")).destination,
                       GuestGramDestination(grant: "folder", member: Self.worker))
        let renamed = GuestFolderMember(target: "t-worker", name: "worker-2")
        XCTAssertEqual(composer.recipient(Self.context(default: "agent-share", members: [Self.api, renamed])).destination,
                       GuestGramDestination(grant: "folder", member: renamed), "a rename keeps the terminal")
        XCTAssertEqual(composer.recipient(Self.context(default: "agent-share", members: [Self.api])).folder,
                       .gone(Self.worker), "a pinned member that left shows gone, Send off")

        composer.draftChanged(isEmpty: true, Self.context(default: "agent-share"))
        composer.sharesChanged(["agent-share"])
        XCTAssertEqual(composer.recipient(Self.context(default: "agent-share")).grant, "agent-share",
                       "a cleared draft follows the default again")
        XCTAssertTrue(composer.isPinned == false)
    }

    /// A pinned share that stops sharing Gram is unavailable, never swapped for another.
    func testAPinnedShareThatLeavesIsUnavailable() {
        var composer = GuestGramComposer()
        composer.draftChanged(isEmpty: false, Self.context(default: "agent-share"))
        let onlyFolder = GuestGramComposerContext(grants: ["folder"], defaultGrant: "folder",
                                                  isFolder: { _ in true }, members: { _ in [Self.api] })
        XCTAssertEqual(composer.recipient(onlyFolder), .unavailable(grant: "agent-share"))
        XCTAssertNil(composer.recipient(onlyFolder).destination)
    }

    // MARK: - G3: Reply never binds by name

    /// P1 (reply picks by stale name): the guest picked worker, then replies to a historical
    /// row "from api". Rows carry no terminal, and t-worker could carry the name "api" now:
    /// the pick clears and Send waits for an explicit choice.
    func testReplyOnAFolderRowRequiresAnExplicitPick() {
        let impostor = GuestFolderMember(target: "t-worker", name: "api")
        let ctx = Self.context(default: "folder", members: [impostor, Self.api])
        var composer = GuestGramComposer()
        composer.pickMember(impostor, in: "folder")
        composer.draftChanged(isEmpty: false, ctx)

        composer.reply(to: "folder", isFolder: true)
        XCTAssertEqual(composer.recipient(ctx).folder, .unchosen)
        XCTAssertNil(composer.recipient(ctx).destination, "nothing is posted to t-worker")
        XCTAssertEqual(composer.recipient(ctx).problem(label: "Research"), "Choose an agent in folder Research.")

        composer.pickMember(Self.api, in: "folder")
        XCTAssertEqual(composer.recipient(ctx).destination, GuestGramDestination(grant: "folder", member: Self.api))

        var single = GuestGramComposer()
        single.reply(to: "folder", isFolder: true)
        XCTAssertNil(single.recipient(Self.context(default: "folder", members: [Self.api])).destination,
                     "even a sole live member is not assumed to be the row's sender")
    }
}
