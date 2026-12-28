import Foundation
import XCTest
@testable import HerdrKit

final class PromptLogTests: XCTestCase {

    private func decodeCapabilities(_ json: String) throws -> ServerCapabilities {
        try JSONDecoder().decode(ServerCapabilities.self, from: Data(json.utf8))
    }

    // MARK: - Capability

    func testCapabilityDecodesAndDefaultsOff() throws {
        XCTAssertTrue(try decodeCapabilities(#"{"prompt_log":true}"#).promptLog)
        XCTAssertFalse(try decodeCapabilities(#"{"prompt_log":false}"#).promptLog)
        XCTAssertFalse(try decodeCapabilities(#"{}"#).promptLog,
                       "older daemons omit prompt_log and must default false")
    }

    // MARK: - Entry decoding

    func testDecodeAllStatesAndUnknownStateToleratedAsGone() throws {
        let json = #"""
        {
          "entries": [
            {"id":"pl-1","created_unix_ms":1000,"pane_id":"w1:p1","terminal_id":"t1","agent":"omp","agent_name":"atlas","author":"owner","via":"chat","text":"Ship it","text_truncated":false,"state":"queued","read":false,"needs_you":false},
            {"id":"pl-2","created_unix_ms":2000,"pane_id":"w1:p2","terminal_id":"t2","agent":"claude","agent_name":"nova","author":"owner","via":"chat","text":"Run tests","text_truncated":true,"state":"working","read":false,"needs_you":true},
            {"id":"pl-3","created_unix_ms":3000,"pane_id":"w1:p3","terminal_id":"t3","agent":"codex","agent_name":"quill","author":"owner","via":"chat","text":"Draft changelog","text_truncated":false,"state":"replied","replied_unix_ms":3500,"reply":"Done: 14 entries","read":false,"needs_you":false},
            {"id":"pl-4","created_unix_ms":4000,"pane_id":"w1:p4","terminal_id":"t4","author":"owner","via":"terminal","text_truncated":false,"state":"stopped","read":true},
            {"id":"pl-5","created_unix_ms":5000,"pane_id":"w1:p5","terminal_id":"t5","author":"guest","guest":{"id":"g1","name":"Alex"},"via":"chat","text":"Check staging","text_truncated":false,"state":"gone","read":false},
            {"id":"pl-6","created_unix_ms":6000,"pane_id":"w1:p6","terminal_id":"t6","author":"owner","via":"chat","state":"some_future_state","read":false}
          ],
          "open": 2,
          "unread": 3,
          "revision": 42
        }
        """#
        let result = try JSONDecoder().decode(PromptLogListResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.open, 2)
        XCTAssertEqual(result.unread, 3)
        XCTAssertEqual(result.revision, 42)
        XCTAssertEqual(result.entries.count, 6)

        XCTAssertEqual(result.entries[0].state, .queued)
        XCTAssertEqual(result.entries[0].displayAgentName, "atlas")
        XCTAssertEqual(result.entries[0].displayPrompt, "Ship it")

        XCTAssertEqual(result.entries[1].state, .working)
        XCTAssertTrue(result.entries[1].needsYou)
        XCTAssertTrue(result.entries[1].textTruncated)

        XCTAssertEqual(result.entries[2].state, .replied)
        XCTAssertEqual(result.entries[2].repliedUnixMs, 3500)
        XCTAssertEqual(result.entries[2].reply, "Done: 14 entries")
        XCTAssertTrue(result.entries[2].canMarkRead)

        XCTAssertEqual(result.entries[3].state, .stopped)
        XCTAssertEqual(result.entries[3].via, .terminal)
        XCTAssertNil(result.entries[3].text)
        XCTAssertEqual(result.entries[3].displayPrompt, "Typed in terminal")
        XCTAssertTrue(result.entries[3].isUntitledTerminalPrompt)
        XCTAssertEqual(result.entries[3].displayAgentName, "w1:p4")
        XCTAssertFalse(result.entries[3].canMarkRead)

        XCTAssertEqual(result.entries[4].state, .gone)
        XCTAssertEqual(result.entries[4].author, .guest)
        XCTAssertEqual(result.entries[4].guest, PromptLogGuest(id: "g1", name: "Alex"))

        XCTAssertEqual(result.entries[5].state, .gone,
                       "unknown future states must decode as .gone instead of failing")
    }

    func testDecodeMinimalEntryWithOptionalFieldsAbsent() throws {
        let json = #"{"id":"pl-min","created_unix_ms":100,"pane_id":"w1:p1","terminal_id":"t1","state":"working"}"#
        let entry = try JSONDecoder().decode(PromptLogEntry.self, from: Data(json.utf8))
        XCTAssertEqual(entry.id, "pl-min")
        XCTAssertNil(entry.agent)
        XCTAssertNil(entry.agentName)
        XCTAssertEqual(entry.author, .owner)
        XCTAssertNil(entry.guest)
        XCTAssertEqual(entry.via, .chat)
        XCTAssertNil(entry.text)
        XCTAssertFalse(entry.textTruncated)
        XCTAssertEqual(entry.state, .working)
        XCTAssertNil(entry.repliedUnixMs)
        XCTAssertNil(entry.reply)
        XCTAssertFalse(entry.read)
        XCTAssertFalse(entry.needsYou)
    }

    // MARK: - Stream event decoding

    func testStreamLineDecoding() throws {
        XCTAssertEqual(
            try PromptLogStreamLine.decode(#"{"id":"1","result":{"type":"subscription_started"}}"#),
            .started
        )
        XCTAssertEqual(
            try PromptLogStreamLine.decode(#"{"event":"prompt_log.changed","data":{"revision":9}}"#),
            .changed(PromptLogChanged(revision: 9))
        )
        XCTAssertEqual(
            try PromptLogStreamLine.decode(#"{"event":"prompt_log_changed","data":{"revision":10}}"#),
            .changed(PromptLogChanged(revision: 10))
        )
        XCTAssertEqual(
            try PromptLogStreamLine.decode(#"{"event":"heartbeat","data":{}}"#),
            .other
        )
        XCTAssertThrowsError(
            try PromptLogStreamLine.decode(#"{"id":"1","error":{"code":"forbidden","message":"owner only"}}"#)
        ) { error in
            XCTAssertEqual((error as? APIError)?.code, "forbidden")
        }
    }

    // MARK: - Client request routing

    func testClientPromptLogAndMarkReadRequests() async throws {
        let transport = RecordingTransport { method, _ in
            switch method {
            case "prompt_log.list":
                return #"{"id":"x","result":{"entries":[],"open":0,"unread":0,"revision":3}}"#
            case "prompt_log.mark_read":
                return #"{"id":"x","result":{"marked":2,"revision":4}}"#
            default:
                return RecordingTransport.emptyResult
            }
        }
        let client = HerdrClient(transport: transport)

        let list = try await client.promptLog(machine: "hetzner-1", includeGuests: true, limit: 50, beforeID: "pl-9")
        XCTAssertEqual(list.revision, 3)
        let listReq = try transport.last()
        XCTAssertEqual(listReq.method, "prompt_log.list")
        XCTAssertEqual(listReq.params["machine"] as? String, "hetzner-1")
        XCTAssertEqual(listReq.params["include_guests"] as? Bool, true)
        XCTAssertEqual(listReq.params["limit"] as? Int, 50)
        XCTAssertEqual(listReq.params["before_id"] as? String, "pl-9")

        let marked = try await client.promptLogMarkRead(machine: "hetzner-1", ids: ["pl-1", "pl-2"])
        XCTAssertEqual(marked.marked, 2)
        XCTAssertEqual(marked.revision, 4)
        let markReq = try transport.last()
        XCTAssertEqual(markReq.method, "prompt_log.mark_read")
        XCTAssertEqual(markReq.params["machine"] as? String, "hetzner-1")
        XCTAssertEqual(markReq.params["ids"] as? [String], ["pl-1", "pl-2"])
        XCTAssertNil(markReq.params["all"])

        _ = try await client.promptLogMarkRead(all: true)
        let allReq = try transport.last()
        XCTAssertEqual(allReq.params["all"] as? Bool, true)
        XCTAssertNil(allReq.params["machine"])
        XCTAssertNil(allReq.params["ids"])
    }

    // MARK: - Merge, sort, filter, and sectioning

    func testBoardMergesSortsFiltersGuestsAndSections() {
        let localBatch = PromptLogMachineBatch(
            machineAlias: nil,
            machineLabel: "mac-studio",
            entries: [
                PromptLogEntry(id: "pl-1", createdUnixMs: 100, paneID: "w1:p1", terminalID: "t1",
                               agentName: "atlas", state: .working, needsYou: true),
                PromptLogEntry(id: "pl-2", createdUnixMs: 200, paneID: "w1:p2", terminalID: "t2",
                               agentName: "nova", state: .working, needsYou: false),
                PromptLogEntry(id: "pl-3", createdUnixMs: 300, paneID: "w1:p3", terminalID: "t3",
                               agentName: "vega", state: .queued, needsYou: false),
                PromptLogEntry(id: "pl-4", createdUnixMs: 150, paneID: "w1:p4", terminalID: "t4",
                               agentName: "quill", state: .replied, reply: "Done", read: false),
                PromptLogEntry(id: "pl-5", createdUnixMs: 50, paneID: "w1:p5", terminalID: "t5",
                               agentName: "orion", state: .replied, reply: "Old", read: true),
                PromptLogEntry(id: "pl-guest", createdUnixMs: 500, paneID: "w1:p2", terminalID: "t2",
                               agentName: "nova", author: .guest, guest: PromptLogGuest(id: "g1", name: "Alex"),
                               state: .replied, reply: "Hi Alex", read: false),
            ]
        )
        let remoteBatch = PromptLogMachineBatch(
            machineAlias: "hetzner-1",
            machineLabel: "Hetzner",
            entries: [
                PromptLogEntry(id: "pl-r1", createdUnixMs: 400, paneID: "w2:p1", terminalID: "tr1",
                               agentName: "scout", state: .working, needsYou: false),
                PromptLogEntry(id: "pl-r2", createdUnixMs: 250, paneID: "hetzner-1/w2:p2", terminalID: "tr2",
                               agentName: "ci", state: .stopped, read: false),
                PromptLogEntry(id: "pl-r3", createdUnixMs: 75, paneID: "w2:p3", terminalID: "tr3",
                               agentName: "old-ci", state: .gone, read: true),
            ]
        )

        let ownerOnly = PromptLogBoard.build(from: [localBatch, remoteBatch], includeGuests: false)
        XCTAssertEqual(ownerOnly.needsYou.map(\.entry.id), ["pl-1"])
        XCTAssertEqual(ownerOnly.working.map(\.entry.id), ["pl-r1", "pl-3", "pl-2"],
                       "working + queued merged across machines, sorted newest first")
        XCTAssertEqual(ownerOnly.newReplies.map(\.entry.id), ["pl-r2", "pl-4"],
                       "unread replied/stopped/gone sorted newest first; guest excluded")
        XCTAssertEqual(ownerOnly.earlier.map(\.entry.id), ["pl-r3", "pl-5"],
                       "read replied/stopped/gone sorted newest first")
        XCTAssertEqual(ownerOnly.badgeCount, 3, "needs you + new replies; working prompts don't count")
        XCTAssertTrue(ownerOnly.hasUnreadReplies)

        // Qualified pane IDs for federated navigation.
        XCTAssertEqual(ownerOnly.needsYou[0].qualifiedPaneID, "w1:p1")
        XCTAssertEqual(ownerOnly.working[0].qualifiedPaneID, "hetzner-1/w2:p1")
        XCTAssertEqual(ownerOnly.newReplies[0].qualifiedPaneID, "hetzner-1/w2:p2",
                       "already-prefixed pane id must not be double-prefixed")

        let withGuests = PromptLogBoard.build(from: [localBatch, remoteBatch], includeGuests: true)
        XCTAssertEqual(withGuests.newReplies.map(\.entry.id), ["pl-guest", "pl-r2", "pl-4"])
        XCTAssertEqual(withGuests.badgeCount, 4)
    }

    func testBoardShowsOneOpenPromptPerAgent() {
        func open(_ id: String, _ ms: UInt64, _ terminal: String, _ state: PromptLogState,
                  needsYou: Bool = false, pane: String = "w1:p1") -> PromptLogEntry {
            PromptLogEntry(id: id, createdUnixMs: ms, paneID: pane, terminalID: terminal,
                           state: state, needsYou: needsYou)
        }
        let local = PromptLogMachineBatch(machineAlias: nil, machineLabel: "", entries: [
            open("a-old", 100, "ta", .working, needsYou: true),
            open("a-new", 300, "ta", .queued),
            open("b-1", 150, "tb", .queued),
            open("b-2", 250, "tb", .queued),
            open("p-1", 120, "", .queued, pane: "w1:p9"),
            open("p-2", 130, "", .queued, pane: "w1:p9"),
            PromptLogEntry(id: "b-done", createdUnixMs: 50, paneID: "w1:p2", terminalID: "tb",
                           state: .replied, read: false),
        ])
        // Another machine's agent with the same terminal id is another agent.
        let remote = PromptLogMachineBatch(machineAlias: "hetzner-1", machineLabel: "", entries: [
            open("r-1", 200, "ta", .queued),
        ])
        let board = PromptLogBoard.build(from: [local, remote], includeGuests: false)
        XCTAssertEqual(board.needsYou.map(\.entry.id), ["a-old"],
                       "the prompt needing you stands for its agent over a newer one")
        XCTAssertEqual(board.working.map(\.entry.id), ["b-2", "r-1", "p-2"],
                       "otherwise the agent's newest; prompts without a terminal group by pane")
        XCTAssertEqual(board.newReplies.map(\.entry.id), ["b-done"], "finished replies all stay")

        let waiting = PromptLogMachineBatch(machineAlias: nil, machineLabel: "", entries: [
            open("x", 1, "ta", .working, needsYou: true),
            open("y", 2, "ta", .queued, needsYou: true),
            open("z", 3, "tb", .working, needsYou: true),
        ])
        XCTAssertEqual(waiting.badgeCount(includeGuests: false), 2, "each agent needing you counts once")
    }

    // MARK: - Totals, paging, marks, and agent matching

    func testListDecodesNextBeforeID() throws {
        let paged = try JSONDecoder().decode(PromptLogListResult.self, from: Data(
            #"{"entries":[],"open":1,"unread":2,"revision":3,"next_before_id":"pl-9"}"#.utf8))
        XCTAssertEqual(paged.nextBeforeID, "pl-9")
        let last = try JSONDecoder().decode(PromptLogListResult.self, from: Data(
            #"{"entries":[],"open":0,"unread":0,"revision":3,"next_before_id":""}"#.utf8))
        XCTAssertNil(last.nextBeforeID)
    }

    func testPagedFollowsOlderPagesUntilCountedAndDeduplicates() async throws {
        let pages: [String: PromptLogListResult] = [
            "": PromptLogListResult(entries: [entry("a", .replied)], open: 1, unread: 2,
                                    revision: 1, nextBeforeID: "a"),
            "a": PromptLogListResult(entries: [entry("a", .replied), entry("b", .working)],
                                     open: 1, unread: 2, revision: 1, nextBeforeID: "b"),
            "b": PromptLogListResult(entries: [entry("c", .replied)], open: 1, unread: 2,
                                     revision: 1, nextBeforeID: "c"),
            "c": PromptLogListResult(entries: [entry("d", .replied)], open: 1, unread: 2,
                                     revision: 1, nextBeforeID: nil),
        ]
        let read = try await PromptLogListResult.paged { pages[$0 ?? ""]! }
        // Stops once the entries hold herdr's 1 open + 2 unread: page "c" is not asked for.
        XCTAssertEqual(read.entries.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(read.nextBeforeID, "c")
    }

    func testPagedStopsAtCapAndKeepsPagesBeforeAFailure() async throws {
        struct Refused: Error {}
        let endless = try await PromptLogListResult.paged { before in
            let n = Int(before ?? "0")! + 1
            return PromptLogListResult(entries: [entry("e\(n)", .stopped, read: true)],
                                       open: 0, unread: 9, revision: 1, nextBeforeID: "\(n)")
        }
        XCTAssertEqual(endless.entries.count, PromptLogListResult.logCapacity)

        let failed = try await PromptLogListResult.paged { before in
            if before != nil { throw Refused() }
            return PromptLogListResult(entries: [entry("x", .replied)], open: 0, unread: 5,
                                       revision: 1, nextBeforeID: "x")
        }
        XCTAssertEqual(failed.entries.map(\.id), ["x"])
    }

    func testPagedFollowsSmallPagesUntilTheUnreadReplyIsRead() async throws {
        // herdr caps a page by bytes too: here every page holds one row, and the only unread
        // reply is on the eighth. Five pages would leave it behind the cursor (#962).
        let read = try await PromptLogListResult.paged { before in
            let n = Int(before ?? "0")! + 1
            let row = n == 8 ? entry("e\(n)", .replied) : entry("e\(n)", .stopped, read: true)
            return PromptLogListResult(entries: [row], open: 0, unread: 1, revision: 1,
                                       nextBeforeID: n == 10 ? nil : "\(n)")
        }
        XCTAssertEqual(read.entries.count, 8)
        XCTAssertEqual(read.entries.last?.id, "e8")
        XCTAssertTrue(PromptLogListResult.holdsCounted(read.entries, read))
    }

    func testPagedStopsWhenAPageMakesNoProgress() async throws {
        // A cursor already followed, and a page that adds no entry, end the read.
        let stuck = try await PromptLogListResult.paged { before in
            PromptLogListResult(entries: [entry(before == nil ? "a" : "b", .stopped, read: true)],
                                open: 0, unread: 3, revision: 1, nextBeforeID: "c")
        }
        XCTAssertEqual(stuck.entries.map(\.id), ["a", "b"])
        let repeating = try await PromptLogListResult.paged { before in
            PromptLogListResult(entries: [entry("a", .stopped, read: true)], open: 0, unread: 3,
                                revision: 1, nextBeforeID: (before ?? "") + "x")
        }
        XCTAssertEqual(repeating.entries.map(\.id), ["a"])
    }

    func testBadgeUsesHerdrTotalsForTheFilterTheyWereReadWith() {
        let batch = PromptLogMachineBatch(
            machineAlias: nil, machineLabel: "",
            entries: [entry("a", .working), entry("b", .replied),
                      entry("g", .replied, author: .guest), entry("c", .replied, read: true)],
            open: 4, unread: 30, countedGuests: false)
        XCTAssertEqual(batch.badgeCount(includeGuests: false), 30, "herdr's unread; working not counted")
        // Filter changed before the read it asks for: count the unread replies shown.
        XCTAssertEqual(batch.badgeCount(includeGuests: true), 2)
        let untotalled = PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                               entries: batch.entries)
        XCTAssertEqual(untotalled.badgeCount(includeGuests: false), 1)
        let waiting = PromptLogMachineBatch(
            machineAlias: nil, machineLabel: "",
            entries: [PromptLogEntry(id: "n", createdUnixMs: 1, paneID: "w1:n", terminalID: "",
                                     state: .working, needsYou: true), entry("q", .queued)],
            open: 2, unread: 0, countedGuests: false)
        XCTAssertEqual(waiting.badgeCount(includeGuests: false), 1, "only the prompt needing you")
    }

    func testMarksLowerUnreadAndARefusedMarkLeavesTheReplyUnread() {
        let batches = [
            "": PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                      entries: [entry("a", .replied), entry("b", .replied),
                                                entry("w", .working)],
                                      open: 1, unread: 10, countedGuests: false),
            "peer": PromptLogMachineBatch(machineAlias: "peer", machineLabel: "Peer",
                                          entries: [entry("p", .replied)],
                                          open: 0, unread: 1, countedGuests: false),
        ]
        let one = PromptLogMark(machineAlias: nil, ids: ["a", "w"])
        let marked = PromptLogMark.apply([one], to: batches)
        XCTAssertEqual(marked[""]?.entries.filter(\.read).map(\.id), ["a"])
        XCTAssertEqual(marked[""]?.unread, 9)
        XCTAssertEqual(marked[""]?.badgeCount(includeGuests: false), 9)

        // Sent as all: still only its ids, and herdr's total of those on pages not read stays.
        let all = PromptLogMark.apply([PromptLogMark(machineAlias: nil, ids: ["a", "b"], all: true)],
                                      to: batches)
        XCTAssertEqual(all[""]?.entries.filter(\.read).map(\.id), ["a", "b"])
        XCTAssertEqual(all[""]?.unread, 8)

        // Only the marks herdr took are kept: a refused one leaves the batch as read.
        XCTAssertEqual(PromptLogMark.apply([], to: batches), batches)
    }

    func testMarkAllNamesShownRepliesUnlessGuestsIncluded() {
        let batches = [
            PromptLogMachineBatch(machineAlias: "peer", machineLabel: "Peer",
                                  entries: [entry("p", .replied), entry("g", .replied, author: .guest)]),
            PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                  entries: [entry("w", .working), entry("r", .replied, read: true)]),
        ]
        XCTAssertEqual(PromptLogMark.markAll(batches, includeGuests: false),
                       [PromptLogMark(machineAlias: "peer", ids: ["p"])])
        XCTAssertEqual(PromptLogMark.markAll(batches, includeGuests: true),
                       [PromptLogMark(machineAlias: "peer", ids: ["p", "g"], all: true)])
    }

    func testAckedMarkStaysUntilAReadStartedAfterItLands() {
        let unread = ["": PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                                entries: [entry("a", .replied)],
                                                open: 0, unread: 1, countedGuests: false)]
        let mark = PromptLogMark(machineAlias: nil, ids: ["a"])
        // A read starts (1), the mark is sent and herdr takes it (2).
        let staleStart = 1
        var pending = [PromptLogPendingMark(mark: mark, send: 1, acked: 2)]
        // The stale read lands after the ack with the reply still unread: the mark stays.
        pending = PromptLogPendingMark.settle(pending, loaded: [""], fresh: [""], started: staleStart)
        XCTAssertEqual(pending.count, 1)
        // The follow-up read (3) fails: no fresh batch, the mark stays and the reply shows read.
        pending = PromptLogPendingMark.settle(pending, loaded: [""], fresh: [], started: 3)
        XCTAssertEqual(PromptLogMark.apply(pending.map(\.mark), to: unread)[""]?.entries.first?.read,
                       true)
        // A mark still being sent stays whatever the read; a read started after the ack settles it.
        let sending = PromptLogPendingMark(mark: mark, send: 2)
        XCTAssertEqual(PromptLogPendingMark.settle(pending + [sending], loaded: [""], fresh: [""],
                                                   started: 4),
                       [sending])
        // A machine no longer loaded drops its acked marks.
        XCTAssertEqual(PromptLogPendingMark.settle(pending, loaded: [], fresh: [], started: 4), [])
    }

    func testAckedMarkAllLeavesAReplyThatFinishedAfterTheWriteNew() {
        // Mark all read with guests shown: all goes to herdr, only the reply shown shows read.
        let shown = PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                          entries: [entry("w", .working), entry("r", .replied)],
                                          open: 1, unread: 1, countedGuests: true)
        let marks = PromptLogMark.markAll([shown], includeGuests: true)
        XCTAssertEqual(marks, [PromptLogMark(machineAlias: nil, ids: ["r"], all: true)])
        // A read started before the ack lands with a later snapshot (w finished after the write,
        // unread), and the read after fails: that snapshot stays, and the mark over it.
        let pending = PromptLogPendingMark.settle(
            marks.map { PromptLogPendingMark(mark: $0, send: 1, acked: 2) },
            loaded: [""], fresh: [""], started: 1)
        XCTAssertEqual(pending.count, 1)
        let later = ["": PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                               entries: [entry("w", .replied),
                                                         entry("r", .replied, read: true)],
                                               open: 0, unread: 1, countedGuests: true)]
        let after = Array(PromptLogMark.apply(pending.map(\.mark), to: later).values)
        let board = PromptLogBoard.build(from: after, includeGuests: true)
        XCTAssertEqual(board.newReplies.map(\.entry.id), ["w"])
        XCTAssertEqual(board.earlier.map(\.entry.id), ["r"])
        XCTAssertEqual(after.reduce(0) { $0 + $1.badgeCount(includeGuests: true) }, 1)
        // A snapshot from before the write still shows r unread: shown read, off herdr's total.
        let stale = ["": shown]
        XCTAssertEqual(PromptLogMark.apply(pending.map(\.mark), to: stale)[""]?
            .badgeCount(includeGuests: true), 0)
        // Pages read across the write: r unread on the older page, w finished on the newer one,
        // whose total is herdr's. The total is never below the unread replies shown.
        let mixed = ["": PromptLogMachineBatch(machineAlias: nil, machineLabel: "",
                                               entries: [entry("r", .replied), entry("w", .replied)],
                                               open: 0, unread: 1, countedGuests: true)]
        XCTAssertEqual(PromptLogMark.apply(pending.map(\.mark), to: mixed)[""]?
            .badgeCount(includeGuests: true), 1)
    }

    func testMatchedAgentPrefersTerminalAfterAWorkspaceMove() throws {
        func agent(_ pane: String, terminal: String) throws -> AgentInfo {
            try JSONDecoder().decode(AgentInfo.self, from: Data(
                #"{"pane_id":"\#(pane)","terminal_id":"\#(terminal)"}"#.utf8))
        }
        // The prompt went to w1:p1 (terminal t1), since moved to w2:p5; w1:p1 now holds t9.
        let moved = try agent("w2:p5", terminal: "t1")
        let reused = try agent("w1:p1", terminal: "t9")
        let item = PromptLogItem(
            entry: PromptLogEntry(id: "x", createdUnixMs: 1, paneID: "w1:p1", terminalID: "t1",
                                  state: .replied),
            machineAlias: nil, machineLabel: "")
        XCTAssertEqual(item.matchedAgent(in: [reused, moved])?.paneID, "w2:p5")
        let noTerminal = PromptLogItem(
            entry: PromptLogEntry(id: "y", createdUnixMs: 1, paneID: "w1:p1", terminalID: "",
                                  state: .replied),
            machineAlias: nil, machineLabel: "")
        XCTAssertEqual(noTerminal.matchedAgent(in: [reused, moved])?.paneID, "w1:p1")
        XCTAssertEqual(item.target(in: [reused, moved], livePaneIDs: nil).paneID, "w2:p5")
        XCTAssertEqual(noTerminal.target(in: [reused, moved], livePaneIDs: nil).paneID, "w1:p1")
    }

    func testOpenNeverRoutesAKnownTerminalToAnotherPane() throws {
        // #960: the prompt went to terminal t1 in w1:p1; t1 is closed or archived and t9 holds
        // w1:p1 now. Open must not land on t9, and an archived t1 has no pane to open.
        let reused = try JSONDecoder().decode(AgentInfo.self, from: Data(
            #"{"pane_id":"w1:p1","terminal_id":"t9"}"#.utf8))
        let archived = try JSONDecoder().decode(AgentInfo.self, from: Data(
            #"{"pane_id":"","terminal_id":"t1","archived":{"at":"2026-11-30T18:00:00Z"}}"#.utf8))
        let item = PromptLogItem(
            entry: PromptLogEntry(id: "x", createdUnixMs: 1, paneID: "w1:p1", terminalID: "t1",
                                  state: .replied),
            machineAlias: nil, machineLabel: "")
        XCTAssertNil(item.matchedAgent(in: [reused]), "a closed terminal matches nobody")
        XCTAssertEqual(item.target(in: [reused], livePaneIDs: nil), .unavailable(nil))
        XCTAssertEqual(item.matchedAgent(in: [reused, archived])?.isArchived, true)
        XCTAssertEqual(item.target(in: [reused, archived], livePaneIDs: nil), .archived(archived),
                       "an archived terminal opens nothing and keeps its metadata")
    }

    func testTargetOpensOnlyAPaneTheCensusStillLists() throws {
        // #1012: t1 is on the board in w2:p5, but herdr no longer lists w2:p5 (stopped). Row
        // status and Open read one answer: unavailable, keeping the agent for its name.
        let stopped = try JSONDecoder().decode(AgentInfo.self, from: Data(
            #"{"pane_id":"w2:p5","terminal_id":"t1"}"#.utf8))
        let item = PromptLogItem(
            entry: PromptLogEntry(id: "x", createdUnixMs: 1, paneID: "w1:p1", terminalID: "t1",
                                  state: .replied),
            machineAlias: nil, machineLabel: "")
        XCTAssertEqual(item.target(in: [stopped], livePaneIDs: ["w9:p9"]), .unavailable(stopped))
        XCTAssertEqual(item.target(in: [stopped], livePaneIDs: ["w2:p5"]),
                       .live(paneID: "w2:p5", agent: stopped))
        let noTerminal = PromptLogItem(
            entry: PromptLogEntry(id: "y", createdUnixMs: 1, paneID: "w1:p1", terminalID: "",
                                  state: .replied),
            machineAlias: nil, machineLabel: "")
        XCTAssertNil(noTerminal.target(in: [], livePaneIDs: ["w2:p5"]).paneID,
                     "a pane id the census does not list opens nothing")
        XCTAssertEqual(noTerminal.target(in: [], livePaneIDs: ["w1:p1"]).paneID, "w1:p1")
    }
    func testPopoverStateAllowsOnlyOneActiveSourceAtATime() {
        var state = PromptLogPopoverState()
        XCTAssertNil(state.activeSourceID)
        XCTAssertFalse(state.isPresented(for: "list"))
        XCTAssertFalse(state.isPresented(for: "pane"))

        state.setPresented(true, for: "list")
        XCTAssertTrue(state.isPresented(for: "list"))
        XCTAssertFalse(state.isPresented(for: "pane"))

        // Opening the second clock while the first is open transfers ownership so only one
        // popover is open at a time (wide layout: sidebar + agent detail side by side).
        state.setPresented(true, for: "pane")
        XCTAssertFalse(state.isPresented(for: "list"))
        XCTAssertTrue(state.isPresented(for: "pane"))

        // A delayed dismiss callback from the first popover must not close the second one.
        state.setPresented(false, for: "list")
        XCTAssertTrue(state.isPresented(for: "pane"))

        state.setPresented(false, for: "pane")
        XCTAssertNil(state.activeSourceID)
        XCTAssertFalse(state.isPresented(for: "pane"))

        state.setPresented(true, for: "list")
        state.dismiss()
        XCTAssertNil(state.activeSourceID)
    }

    /// herdrup#1544: "No recent prompts" only once every machine answered.
    func testEmptyHistoryTellsNotReadYetAndFailedFromNoPrompts() {
        let machines = [GuestMachine(alias: nil, label: "studio"), GuestMachine(alias: "pi", label: "pi"),
                        GuestMachine(alias: "air", label: "air")]
        var reads = PromptLogReads()
        XCTAssertEqual(reads.emptyText(for: machines), "Loading…")
        reads.record(alias: nil, answered: true)
        reads.record(alias: "air", answered: true)
        XCTAssertEqual(reads.emptyText(for: machines), "Loading…")
        XCTAssertNil(reads.failureNote(for: machines))

        reads.record(alias: "pi", answered: false)
        XCTAssertEqual(reads.emptyText(for: machines), "Couldn't load prompts: pi")
        reads.record(alias: nil, answered: false)
        XCTAssertEqual(reads.failureNote(for: machines), "Couldn't load prompts: studio, pi")

        reads.record(alias: nil, answered: true)
        reads.record(alias: "pi", answered: true)
        XCTAssertNil(reads.failureNote(for: machines))
        XCTAssertEqual(reads.emptyText(for: machines), "No recent prompts")

        // A removed machine no longer counts; added again it is not read yet.
        reads.prune(keepingAliases: ["pi"])
        XCTAssertEqual(reads.emptyText(for: Array(machines.prefix(2))), "No recent prompts")
        XCTAssertEqual(reads.emptyText(for: machines), "Loading…")
    }

    /// herdrup#1596: a failed `machine.status` may hide a saved machine, so it is not "no prompts".
    func testUnreadSavedMachinesAreAFailureNotNoPrompts() {
        let machines = [GuestMachine(alias: nil, label: "studio"), GuestMachine(alias: "pi", label: "pi")]
        var reads = PromptLogReads()
        reads.recordSavedMachines(answered: false)
        reads.record(alias: nil, answered: true)
        reads.record(alias: "pi", answered: true)
        XCTAssertEqual(reads.emptyText(for: machines), "Couldn't load prompts")
        reads.record(alias: "pi", answered: false)
        XCTAssertEqual(reads.failureNote(for: machines), "Couldn't load prompts: pi")

        // A server that stops and starts offering prompt history has not named them since.
        reads.reset()
        XCTAssertEqual(reads.failureNote(for: machines), "Couldn't load prompts")

        reads.recordSavedMachines(answered: true)
        XCTAssertEqual(reads.emptyText(for: machines), "Loading…")
        reads.record(alias: nil, answered: true)
        reads.record(alias: "pi", answered: true)
        XCTAssertEqual(reads.emptyText(for: machines), "No recent prompts")
    }

    /// herdrup#1595: a failure on opening the sheet must not wait out the unsupported mark.
    func testAFailedReprobeIsAskedAgainByTheNextPoll() {
        var filter = PromptLogPeerFilter(reprobeInterval: 600)
        filter.recordUnsupported(alias: "pi", at: 0)
        filter.recordUnsupported(alias: "air", at: 0)
        filter.clearUnsupported(alias: "pi")
        XCTAssertTrue(filter.shouldQuery(alias: "pi", now: 30))
        XCTAssertFalse(filter.shouldQuery(alias: "air", now: 30))
    }

    func testPeerFilterSkipsUnsupportedPeersAndLimitsLocalRefresh() {
        var filter = PromptLogPeerFilter(reprobeInterval: 600)
        let t0: TimeInterval = 10_000

        // Local machine is always queried on local-only refresh; remote peers are not.
        XCTAssertTrue(filter.shouldQuery(alias: nil, now: t0, onlyAliases: [""]))
        XCTAssertFalse(filter.shouldQuery(alias: "hetzner2", now: t0, onlyAliases: [""]))
        XCTAssertTrue(filter.shouldQuery(alias: "hetzner2", now: t0, onlyAliases: nil))

        // After pi-burj answers unsupported, full refreshes skip it until reprobeInterval elapses.
        filter.recordUnsupported(alias: "pi-burj", at: t0)
        XCTAssertFalse(filter.shouldQuery(alias: "pi-burj", now: t0 + 30))
        XCTAssertFalse(filter.shouldQuery(alias: "pi-burj", now: t0 + 599))
        XCTAssertTrue(filter.shouldQuery(alias: "pi-burj", now: t0 + 600))
        // Local machine is never cached as unsupported by peer filter.
        filter.recordUnsupported(alias: nil, at: t0)
        filter.recordUnsupported(alias: "", at: t0)
        XCTAssertTrue(filter.shouldQuery(alias: nil, now: t0 + 1))

        // Pruning drops peers that left the federation list so rejoining peers are re-probed.
        filter.prune(keepingAliases: ["hetzner2"])
        XCTAssertTrue(filter.shouldQuery(alias: "pi-burj", now: t0 + 30))

        // Recording a successful read clears unsupported status immediately.
        filter.recordUnsupported(alias: "pi-burj", at: t0)
        XCTAssertFalse(filter.shouldQuery(alias: "pi-burj", now: t0 + 30))
        // Explicit sheet open (`includeUnsupported: true`) always re-probes unsupported peers.
        XCTAssertTrue(filter.shouldQuery(alias: "pi-burj", now: t0 + 30, includeUnsupported: true))
        filter.clearUnsupported(alias: "pi-burj")
        XCTAssertTrue(filter.shouldQuery(alias: "pi-burj", now: t0 + 30))

        // Reachability change clears unsupported peer immediately, and a stale in-flight pass
        // started before that clear cannot re-poison it.
        filter.recordUnsupported(alias: "pi-burj", at: t0, startedSeq: 1)
        let prev = [PeerSummary(alias: "pi-burj", label: "pi-burj", agentCount: 1, reachability: .offline)]
        let next = [PeerSummary(alias: "pi-burj", label: "pi-burj", agentCount: 1, reachability: .reachable)]
        let cleared = filter.clearReconnected(previous: prev, next: next, seq: 10)
        XCTAssertEqual(cleared, ["pi-burj"])
        XCTAssertTrue(filter.shouldQuery(alias: "pi-burj", now: t0 + 30))
        filter.recordUnsupported(alias: "pi-burj", at: t0 + 40, startedSeq: 9)
        XCTAssertTrue(filter.shouldQuery(alias: "pi-burj", now: t0 + 45))
        filter.recordUnsupported(alias: "pi-burj", at: t0 + 45, startedSeq: 11)
        XCTAssertFalse(filter.shouldQuery(alias: "pi-burj", now: t0 + 50))

        // A federated machine with zero agents on the board is absent from PeerSummary; unrelated
        // changes to other peers must NOT drop its unsupported cache entry.
        let otherPrev = [PeerSummary(alias: "hetzner2", label: "hetzner2", agentCount: 1, reachability: .reachable)]
        let otherNext = [PeerSummary(alias: "hetzner2", label: "hetzner2", agentCount: 2, reachability: .degraded)]
        let idleCleared = filter.clearReconnected(previous: otherPrev, next: otherNext, seq: 12)
        XCTAssertEqual(idleCleared, [])
        XCTAssertFalse(filter.shouldQuery(alias: "pi-burj", now: t0 + 60))

        // #1451: peer upgrades and reconnects while its VERY FIRST probe (startedSeq=1) is still
        // in flight and `unsupportedAt` is still empty. The stale `unsupported` reply from that
        // first probe must NOT poison the peer, so the next ambient refresh still queries it.
        var fresh = PromptLogPeerFilter(reprobeInterval: 600)
        let firstPrev = [PeerSummary(alias: "pi", label: "pi", agentCount: 1, reachability: .offline)]
        let firstNext = [PeerSummary(alias: "pi", label: "pi", agentCount: 1, reachability: .reachable)]
        let firstCleared = fresh.clearReconnected(previous: firstPrev, next: firstNext, seq: 2)
        XCTAssertEqual(firstCleared, [])
        fresh.recordUnsupported(alias: "pi", at: t0 + 10, startedSeq: 1)
        XCTAssertTrue(fresh.shouldQuery(alias: "pi", now: t0 + 20))
    }
}

private func entry(_ id: String, _ state: PromptLogState, read: Bool = false,
                   author: PromptLogAuthor = .owner) -> PromptLogEntry {
    PromptLogEntry(id: id, createdUnixMs: 1, paneID: "w1:\(id)", terminalID: "",
                   author: author, state: state, read: read)
}
