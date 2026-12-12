import Foundation
import XCTest
@testable import HerdrKit

/// Review P2 (herdrup#339): guest Gram refreshes run over separate relay sessions and can
/// finish out of order; only the newest may shape the list.
@MainActor
final class GuestGramFeedTests: XCTestCase {

    /// A host that answers each call with the next scripted reply, but holds the replies of
    /// the calls listed in `held` until the test releases them.
    private final class OutOfOrderHost: HerdrTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let replies: [String]
        private let held: Set<Int>
        private var calls = 0
        private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]
        private var released: Set<Int> = []

        init(replies: [String], held: Set<Int>) {
            self.replies = replies
            self.held = held
        }

        var started: Int { lock.withLock { calls } }

        func release(_ call: Int) {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released.insert(call)
                return waiting.removeValue(forKey: call)
            }
            continuation?.resume()
        }

        func roundTrip(_ requestLine: String) async throws -> String {
            let index = lock.withLock { () -> Int in calls += 1; return calls - 1 }
            if held.contains(index) {
                await withCheckedContinuation { continuation in
                    let ready = lock.withLock { () -> Bool in
                        if released.contains(index) { return true }
                        waiting[index] = continuation
                        return false
                    }
                    if ready { continuation.resume() }
                }
            }
            let object = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            return replies[index].replacingOccurrences(of: "$ID", with: object?["id"] as? String ?? "x")
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private static func page(_ ids: [String], hasMore: Bool = false) -> String {
        let messages = ids.enumerated().map { index, id in
            #"{"id":"\#(id)","direction":"agent_to_owner","from":"llm-opt","text":"\#(id)","created_unix_ms":\#(2_000 - index),"read":false}"#
        }
        return #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":\#(hasMore),"messages":[\#(messages.joined(separator: ","))]}}"#
    }

    private func waitUntil(_ host: OutOfOrderHost, started count: Int) async {
        for _ in 0..<500 where host.started < count {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertEqual(host.started, count)
    }

    /// The first refresh (before a push) answers after the second (for the push): the push's
    /// Gram must stay in the list.
    func testAnOlderRefreshThatAnswersLastDoesNotHideANewerGram() async {
        let host = OutOfOrderHost(replies: [Self.page(["m1"]), Self.page(["m2", "m1"])], held: [0])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()

        let older = Task { await feed.refresh(client: client) }
        await waitUntil(host, started: 1)
        let newerApplied = await feed.refresh(client: client)
        XCTAssertTrue(newerApplied)
        XCTAssertEqual(feed.messages.map(\.id), ["m2", "m1"])

        host.release(0)
        let olderApplied = await older.value
        XCTAssertFalse(olderApplied, "an overtaken refresh applies nothing")
        XCTAssertEqual(feed.messages.map(\.id), ["m2", "m1"], "the newer Gram stays")
        XCTAssertEqual(feed.unreadCount, 2)
    }

    /// An older failure that lands after a newer success must not show an error either.
    func testAnOlderFailureThatAnswersLastLeavesTheNewerList() async {
        let failure = #"{"id":"$ID","error":{"code":"host_busy","message":"busy"}}"#
        let host = OutOfOrderHost(replies: [failure, Self.page(["m2"])], held: [0])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()

        let older = Task { await feed.refresh(client: client) }
        await waitUntil(host, started: 1)
        await feed.refresh(client: client)
        host.release(0)
        _ = await older.value
        XCTAssertNil(feed.lastError, "the newest answer succeeded")
        XCTAssertEqual(feed.messages.map(\.id), ["m2"])
    }

    /// An older page fetched before a refresh replaced the list is dropped rather than
    /// appended to the new one.
    func testAnOlderPageFetchedBeforeARefreshIsDropped() async {
        let host = OutOfOrderHost(
            replies: [Self.page(["m3", "m2"], hasMore: true), Self.page(["m1"]), Self.page(["m9", "m3"], hasMore: false)],
            held: [1])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()
        await feed.refresh(client: client)
        XCTAssertTrue(feed.hasMore)

        let more = Task { try? await feed.loadMore(client: client) }
        await waitUntil(host, started: 2)
        await feed.refresh(client: client)
        host.release(1)
        _ = await more.value
        XCTAssertEqual(feed.messages.map(\.id), ["m9", "m3"])
        XCTAssertFalse(feed.hasMore)
    }

    /// CI (#702, j_5b6a9810 / j_359c2da7): the conversation opens with a refresh and, when the
    /// strict floor hides every row, an older page at once. A refresh that lands while the
    /// page is out but leaves the list ending at the page's cursor must not drop the page's
    /// answer: a failure is kept (the screen offers Retry) and a page is appended. Dropping
    /// them left the floor pager spinning forever.
    func testARefreshKeepingTheCursorDoesNotDropTheOlderPage() async throws {
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"gram store busy"}}"#
        do {
            let host = OutOfOrderHost(replies: [Self.page(["z"], hasMore: true), failure, Self.page(["z"], hasMore: true)],
                                      held: [1])
            let client = HerdrClient(transport: host)
            let feed = GuestGramFeed()
            await feed.refresh(client: client)
            let more = Task { () -> Error? in
                do { try await feed.loadMore(client: client); return nil } catch { return error }
            }
            await waitUntil(host, started: 2)
            await feed.refresh(client: client)
            host.release(1)
            let thrown = await more.value
            XCTAssertNotNil(thrown, "the failure reaches the caller")
            XCTAssertNotNil(feed.pageError, "and is kept: the list still ends at the failed page's cursor")
        }
        do {
            let host = OutOfOrderHost(replies: [Self.page(["z"], hasMore: true), Self.page(["y"]), Self.page(["z"], hasMore: true)],
                                      held: [1])
            let client = HerdrClient(transport: host)
            let feed = GuestGramFeed()
            await feed.refresh(client: client)
            let more = Task { try? await feed.loadMore(client: client) }
            await waitUntil(host, started: 2)
            await feed.refresh(client: client)
            host.release(1)
            _ = await more.value
            XCTAssertEqual(feed.messages.map(\.id), ["z", "y"], "the page below the unchanged cursor is appended")
            XCTAssertFalse(feed.hasMore)
        }
    }

    /// Review 2 (#702): an older page that fails is kept as state, not only thrown, so a
    /// conversation whose rows the strict floor all hides can offer Retry; the next page
    /// that lands, or a refresh, clears it.
    func testAFailedOlderPageIsKeptUntilAPageLands() async throws {
        let first = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":true,"messages":[{"id":"z","direction":"agent_to_owner","from":"a","text":"z","created_unix_ms":500,"read":false}]}}"#
        let older = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":false,"messages":[{"id":"y","direction":"agent_to_owner","from":"a","text":"y","created_unix_ms":500,"read":true}]}}"#
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"gram store busy"}}"#
        let host = ScriptedHost([first, failure, older])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()
        await feed.refresh(client: client)
        var thrown: Error?
        do { try await feed.loadMore(client: client) } catch { thrown = error }
        XCTAssertNotNil(thrown, "the failure is thrown")
        XCTAssertNotNil(feed.pageError, "and kept for a screen with no sentinel to show it")
        XCTAssertNil(feed.lastError, "the list itself is fine")
        var changes = 0
        feed.onChange = { changes += 1 }
        feed.clearPageError()
        XCTAssertNil(feed.pageError, "Retry clears it, so the view's paging asks again")
        XCTAssertEqual(changes, 1, "and the view hears it")
        feed.onChange = nil
        XCTAssertFalse(GuestGramMerge(lanes: [feed.lane(grant: "a")]).hasMore == false, "still pageable: Retry can ask again")
        try await feed.loadMore(client: client)
        XCTAssertNil(feed.pageError, "a page that lands clears it")
        XCTAssertEqual(GuestGramMerge(lanes: [feed.lane(grant: "a")]).items.map(\.id), ["a/y", "a/z"])
    }

    /// CI (#702, j_b43f1e71): a recorded page failure stays until the reader retries (or
    /// reopens, which retries): a refresh that lands after it and keeps the list's end (the
    /// same newest page, as the conversation's opening refresh) must not clear it, or the
    /// floor pager asks again at once and Retry is never seen. A refresh that replaces the
    /// end makes the failed cursor moot, and clears it.
    func testARefreshKeepsAFailedPageUnlessItReplacesTheEnd() async {
        let z = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":true,"messages":[{"id":"z","direction":"agent_to_owner","from":"a","text":"z","created_unix_ms":500,"read":false}]}}"#
        let n = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":false,"messages":[{"id":"n","direction":"agent_to_owner","from":"a","text":"n","created_unix_ms":900,"read":false}]}}"#
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"gram store busy"}}"#
        let client = HerdrClient(transport: ScriptedHost([z, failure, z, n]))
        let feed = GuestGramFeed()
        await feed.refresh(client: client)
        try? await feed.loadMore(client: client)
        XCTAssertNotNil(feed.pageError)
        await feed.refresh(client: client)
        XCTAssertNotNil(feed.pageError, "the same newest page keeps the end: the failure stands, with Retry")
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["n"])
        XCTAssertNil(feed.pageError, "a refresh that replaced the end clears the moot failure")
    }

    /// #340: a head refresh that overlaps already-loaded tail rows merges by boundary cursor
    /// rather than strict `< oldestTimestamp`, so a tail message sharing the boundary
    /// millisecond is preserved instead of silently dropped.
    func testARefreshKeepsTailMessagesSharingTheBoundaryTimestamp() async throws {
        let initial = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":true,"messages":[{"id":"m4","direction":"agent_to_owner","from":"a","text":"m4","created_unix_ms":1000,"read":false},{"id":"m3","direction":"agent_to_owner","from":"a","text":"m3","created_unix_ms":1000,"read":false}]}}"#
        let older = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":false,"messages":[{"id":"m2","direction":"agent_to_owner","from":"a","text":"m2","created_unix_ms":1000,"read":true},{"id":"m1","direction":"agent_to_owner","from":"a","text":"m1","created_unix_ms":900,"read":true}]}}"#
        let refreshed = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":true,"messages":[{"id":"m5","direction":"agent_to_owner","from":"a","text":"m5","created_unix_ms":1100,"read":false},{"id":"m4","direction":"agent_to_owner","from":"a","text":"m4","created_unix_ms":1000,"read":false},{"id":"m3","direction":"agent_to_owner","from":"a","text":"m3","created_unix_ms":1000,"read":false}]}}"#
        let client = HerdrClient(transport: ScriptedHost([initial, older, refreshed]))
        let feed = GuestGramFeed()
        await feed.refresh(client: client)
        try await feed.loadMore(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m4", "m3", "m2", "m1"])
        XCTAssertFalse(feed.hasMore)

        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m5", "m4", "m3", "m2", "m1"],
                       "tail message m2 shares createdUnixMs=1000 with boundary m3 and must not be dropped")
        XCTAssertFalse(feed.hasMore, "kept tail preserves exhausted hasMore=false")
    }

    /// #340: when a head refresh has no overlap with the loaded list (e.g. a full page of new
    /// messages arrived), disjoint tail rows are dropped and `hasMore` resets to the refreshed
    /// page's value so nothing is skipped across a silent gap.
    func testARefreshWithoutCursorOverlapDropsDisjointTailAndResetsHasMore() async throws {
        let initial = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":true,"messages":[{"id":"m3","direction":"agent_to_owner","from":"a","text":"m3","created_unix_ms":1000,"read":false}]}}"#
        let older = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":false,"messages":[{"id":"m2","direction":"agent_to_owner","from":"a","text":"m2","created_unix_ms":900,"read":true}]}}"#
        let disjoint = #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":true,"messages":[{"id":"m9","direction":"agent_to_owner","from":"a","text":"m9","created_unix_ms":2000,"read":false},{"id":"m8","direction":"agent_to_owner","from":"a","text":"m8","created_unix_ms":1900,"read":false}]}}"#
        let client = HerdrClient(transport: ScriptedHost([initial, older, disjoint]))
        let feed = GuestGramFeed()
        await feed.refresh(client: client)
        try await feed.loadMore(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m3", "m2"])
        XCTAssertFalse(feed.hasMore)

        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m9", "m8"])
        XCTAssertTrue(feed.hasMore)
    }

    private static func gramPage(_ items: [(id: String, from: String, ms: Int)], hasMore: Bool) -> String {
        let messages = items.map {
            #"{"id":"\#($0.id)","direction":"agent_to_owner","from":"\#($0.from)","text":"\#($0.id)","created_unix_ms":\#($0.ms),"read":true}"#
        }
        return #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":\#(hasMore),"messages":[\#(messages.joined(separator: ","))]}}"#
    }

    private static let api = GuestFolderMember(target: "t-api", name: "api")
    private static let worker = GuestFolderMember(target: "t-worker", name: "worker")

    /// The folder's roster as its host lists it now, for every folder refresh.
    @MainActor private final class Roster {
        var members: [GuestFolderMember]
        init(_ members: [GuestFolderMember]) { self.members = members }
    }

    private func folderFeed(_ roster: Roster) -> GuestGramFeed {
        GuestGramFeed(folder: true, listFolderMembers: { _ in roster.members })
    }

    /// PR #1258 review: a folder feed held an older page with api's Gram when api left the
    /// folder. Whatever refresh comes next (pull-to-refresh, a Gram push for the host, the
    /// refresh after a send), even before any roster poll noticed, shows only what the host
    /// returns now and pages older Grams again under the new scope.
    func testEveryFolderRefreshReplacesRetainedPages() async throws {
        let head = Self.gramPage([("m4", "worker", 1000), ("m3", "worker", 990)], hasMore: true)
        let older = Self.gramPage([("m2", "api", 900), ("m1", "worker", 800)], hasMore: false)
        let refreshed = Self.gramPage([("m5", "worker", 1100), ("m4", "worker", 1000), ("m3", "worker", 990)],
                                      hasMore: true)
        let client = HerdrClient(transport: ScriptedHost([head, older, refreshed]))
        let feed = folderFeed(Roster([Self.api, Self.worker]))
        await feed.refresh(client: client)
        try await feed.loadMore(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m4", "m3", "m2", "m1"])

        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m5", "m4", "m3"], "api's m2 is not kept from an older page")
        XCTAssertFalse(feed.messages.contains { $0.from == "api" })
        XCTAssertTrue(feed.hasMore, "older Grams are paged again under the host's current scope")
    }

    /// A roster poll sees api leave: api's rows go at once, and stay gone when the reload
    /// then fails.
    func testAMemberSetChangeRetiresRowsEvenWhenTheReloadFails() async throws {
        let head = Self.gramPage([("m2", "api", 900), ("m1", "worker", 800)], hasMore: false)
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"transient"}}"#
        let client = HerdrClient(transport: ScriptedHost([head, failure]))
        let roster = Roster([Self.api, Self.worker])
        let feed = folderFeed(roster)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m2", "m1"])

        roster.members = [Self.worker]
        XCTAssertTrue(feed.applyFolderRoster([Self.worker]), "the member set changed")
        XCTAssertEqual(feed.messages, [], "rows read under the old scope go before any reload")
        XCTAssertEqual(feed.unreadCount, 0)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages, [], "a failed reload brings nothing back")
        XCTAssertNotNil(feed.lastError)
    }

    /// A refresh asked before api left answers after the roster change: its page (read
    /// under the old scope) is rejected; the next refresh lands.
    func testARefreshInFlightWhenTheMemberSetChangesIsRejected() async {
        let stale = Self.gramPage([("m2", "api", 900), ("m1", "worker", 800)], hasMore: false)
        let fresh = Self.gramPage([("m3", "worker", 1000), ("m1", "worker", 800)], hasMore: false)
        let host = OutOfOrderHost(replies: [stale, fresh], held: [0])
        let client = HerdrClient(transport: host)
        let roster = Roster([Self.api, Self.worker])
        let feed = folderFeed(roster)

        let older = Task { await feed.refresh(client: client) }
        await waitUntil(host, started: 1)
        roster.members = [Self.worker]
        XCTAssertTrue(feed.applyFolderRoster([Self.worker]))
        host.release(0)
        let staleApplied = await older.value
        XCTAssertFalse(staleApplied, "a reply started under the old scope applies nothing")
        XCTAssertEqual(feed.messages, [])

        let freshApplied = await feed.refresh(client: client)
        XCTAssertTrue(freshApplied)
        XCTAssertEqual(feed.messages.map(\.id), ["m3", "m1"])
    }

    /// An older page asked before the member set changed is dropped when it lands.
    func testAnOlderPageInFlightWhenTheMemberSetChangesIsDiscarded() async throws {
        let head = Self.gramPage([("m4", "worker", 1000), ("m3", "worker", 990)], hasMore: true)
        let older = Self.gramPage([("m2", "api", 900), ("m1", "worker", 800)], hasMore: false)
        let host = OutOfOrderHost(replies: [head, older], held: [1])
        let client = HerdrClient(transport: host)
        let roster = Roster([Self.api, Self.worker])
        let feed = folderFeed(roster)
        await feed.refresh(client: client)

        let paging = Task { try await feed.loadMore(client: client) }
        await waitUntil(host, started: 2)
        roster.members = [Self.worker]
        feed.applyFolderRoster([Self.worker])
        host.release(1)
        try await paging.value
        XCTAssertFalse(feed.messages.contains { $0.id == "m2" }, "the page authorized under the old scope is not shown")
    }

    /// A rename (same terminals) is not a scope change: rows stay and the roster follows.
    func testARenameKeepsRows() async {
        let head = Self.gramPage([("m1", "api", 900)], hasMore: false)
        let client = HerdrClient(transport: ScriptedHost([head]))
        let roster = Roster([Self.api])
        let feed = folderFeed(roster)
        await feed.refresh(client: client)

        let renamed = GuestFolderMember(target: "t-api", name: "api-v2")
        roster.members = [renamed]
        XCTAssertFalse(feed.applyFolderRoster([renamed]))
        XCTAssertEqual(feed.messages.map(\.id), ["m1"])
        XCTAssertEqual(feed.folderMembers, [renamed])
    }

    /// A failed `gram.mark_read` rolls the row back to unread, suppresses retries during the
    /// backoff window, retries once the backoff elapses (or after a refresh recovers from a
    /// connection error), and succeeds without double-sending.
    func testFailedMarkReadRetriesAfterBackoffAndAfterRefreshRecovery() async {
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"transient"}}"#
        let ok = #"{"id":"$ID","result":{"type":"ok"}}"#
        let host = ScriptedHost([
            Self.page(["m1"]),   // 1. initial refresh
            failure,             // 2. first mark_read fails
            ok,                  // 3. retry after backoff succeeds
            Self.page(["m2"]),   // 4. new unread message arrives
            failure,             // 5. mark_read for m2 fails
            failure,             // 6. refresh fails (sets lastError)
            Self.page(["m2"]),   // 7. refresh recovers from failure (clears backoff)
            ok,                  // 8. immediate retry succeeds without waiting out backoff
        ])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()
        let t0 = Date(timeIntervalSince1970: 1_000)

        await feed.refresh(client: client)
        XCTAssertEqual(feed.unreadCount, 1)

        await feed.markRead(["m1"], client: client, now: t0)
        XCTAssertEqual(feed.unreadCount, 1, "failed mark_read rolls back to unread")

        // Still inside cooldown: must not send another mark_read.
        await feed.markRead(["m1"], client: client, now: t0 + GuestGramReadMarks.initialBackoff - 1)
        XCTAssertEqual(feed.unreadCount, 1)

        // Past cooldown: retries and succeeds.
        await feed.markRead(["m1"], client: client, now: t0 + GuestGramReadMarks.initialBackoff)
        XCTAssertEqual(feed.unreadCount, 0, "retry after cooldown marks m1 read")

        // Second message fails mark_read, then connection drops and recovers via refresh.
        await feed.refresh(client: client)
        XCTAssertEqual(feed.unreadCount, 1)
        await feed.markRead(["m2"], client: client, now: t0 + 100)
        XCTAssertEqual(feed.unreadCount, 1)

        await feed.refresh(client: client)
        XCTAssertNotNil(feed.lastError)
        await feed.refresh(client: client)
        XCTAssertNil(feed.lastError)

        // Immediately after recovery (within original backoff), retry must succeed.
        await feed.markRead(["m2"], client: client, now: t0 + 101)
        XCTAssertEqual(feed.unreadCount, 0, "refresh recovery clears read-mark backoff for immediate retry")
    }

    func testResetReadBackoffAllowsImmediateRetryAfterFailedMarkRead() async {
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"transient"}}"#
        let ok = #"{"id":"$ID","result":{"type":"ok"}}"#
        let host = ScriptedHost([Self.page(["m1"]), failure, ok])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()
        let t0 = Date(timeIntervalSince1970: 5_000)

        await feed.refresh(client: client)
        await feed.markRead(["m1"], client: client, now: t0)
        XCTAssertEqual(feed.unreadCount, 1)

        // Still inside backoff without reset.
        await feed.markRead(["m1"], client: client, now: t0 + 1)
        XCTAssertEqual(feed.unreadCount, 1)

        // Explicit reset (e.g. tab return / foreground / pull-to-refresh) retries immediately.
        feed.resetReadBackoff()
        await feed.markRead(["m1"], client: client, now: t0 + 1)
        XCTAssertEqual(feed.unreadCount, 0)
    }

    /// F2a: a failed `gram.mark_read` followed by a successful `refresh` returning the exact
    /// same row IDs (even without an intervening failed refresh) clears read-mark backoff so
    /// an immediate retry succeeds.
    func testFailedMarkReadThenSameIDSuccessfulRefreshClearsBackoffForImmediateRetry() async {
        let failure = #"{"id":"$ID","error":{"code":"internal","message":"transient"}}"#
        let ok = #"{"id":"$ID","result":{"type":"ok"}}"#
        let host = ScriptedHost([
            Self.page(["m1"]), // 1. initial refresh
            failure,           // 2. mark_read fails transiently (lastError remains nil)
            Self.page(["m1"]), // 3. subsequent refresh succeeds with the exact same row IDs
            ok,                // 4. immediate retry succeeds without waiting out backoff
        ])
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()
        let t0 = Date(timeIntervalSince1970: 6_000)

        await feed.refresh(client: client)
        XCTAssertEqual(feed.unreadCount, 1)

        await feed.markRead(["m1"], client: client, now: t0)
        XCTAssertEqual(feed.unreadCount, 1, "failed mark_read restores unread state")
        XCTAssertNil(feed.lastError, "no refresh failed")

        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m1"], "same row IDs returned")
        XCTAssertNil(feed.lastError)

        await feed.markRead(["m1"], client: client, now: t0 + 1)
        XCTAssertEqual(feed.unreadCount, 0, "successful same-ID refresh clears backoff for immediate retry")
    }

    /// F2 (#1185): a `refresh` started BEFORE `markRead` confirmed must preserve the confirmed
    /// read when its stale reply lands after confirmation, while a newer `refresh` started
    /// AFTER confirmation is respected (server's word wins) and settles the confirmed-read stamp.
    func testConfirmedReadSurvivesOlderRefreshButRespectsNewerRefresh() async {
        let ok = #"{"id":"$ID","result":{"type":"ok"}}"#
        let host = OutOfOrderHost(
            replies: [
                Self.page(["m1"]), // 0: initial load (m1 unread)
                Self.page(["m1"]), // 1: older refresh started before markRead confirms (held; stale unread)
                ok,                // 2: mark_read succeeds
                Self.page(["m1"]), // 3: newer refresh started AFTER confirmation (server reports unread)
            ],
            held: [1]
        )
        let client = HerdrClient(transport: host)
        let feed = GuestGramFeed()
        let t0 = Date(timeIntervalSince1970: 7_000)

        await feed.refresh(client: client)
        XCTAssertEqual(feed.unreadCount, 1)

        // Start refresh #1 before markRead confirms.
        let olderRefresh = Task { await feed.refresh(client: client) }
        await waitUntil(host, started: 2)

        // Confirm mark_read while refresh #1 is in flight.
        await feed.markRead(["m1"], client: client, now: t0)
        XCTAssertEqual(feed.unreadCount, 0)

        // Release older refresh #1 with stale read=false: must stay read.
        host.release(1)
        let olderApplied = await olderRefresh.value
        XCTAssertTrue(olderApplied)
        XCTAssertEqual(feed.unreadCount, 0, "refresh started before confirmation must not revert confirmed read")

        // Start a NEWER refresh #2 AFTER confirmation: its answer reflects post-confirm state and wins.
        let newerApplied = await feed.refresh(client: client)
        XCTAssertTrue(newerApplied)
        XCTAssertEqual(feed.unreadCount, 1, "refresh started after confirmation must be respected")
    }

    /// Answers each call with the next scripted line.
    private final class ScriptedHost: HerdrTransport, @unchecked Sendable {
        private var lines: [String]
        private let lock = NSLock()
        init(_ lines: [String]) { self.lines = lines }
        func roundTrip(_ requestLine: String) async throws -> String {
            let object = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            let line = lock.withLock { lines.removeFirst() }
            return line.replacingOccurrences(of: "$ID", with: object?["id"] as? String ?? "x")
        }
        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }
}
