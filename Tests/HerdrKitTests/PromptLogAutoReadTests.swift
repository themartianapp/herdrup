import Foundation
import XCTest
@testable import HerdrKit

/// Read once seen, ported from herdrup desktop's `promptLogModel.test.ts` and
/// `chatJumpMine.test.ts` (auto-read cases), on the legacy owner rule this app keeps.
final class PromptLogAutoReadTests: XCTestCase {

    private static let T: UInt64 = 1_700_000_000_000
    private let cut = String(repeating: "x", count: 512)

    // MARK: - Fixtures

    private func entry(_ id: String, state: PromptLogState = .replied, created: UInt64 = 1_000,
                       pane: String = "w1:p1", terminal: String = "t1", via: PromptLogVia = .chat,
                       author: PromptLogAuthor = .owner, text: String? = "fix the build",
                       truncated: Bool = false, replied: UInt64? = nil, reply: String? = nil,
                       read: Bool = false, needsYou: Bool = false) -> PromptLogEntry {
        PromptLogEntry(id: id, createdUnixMs: created, paneID: pane, terminalID: terminal,
                       author: author, via: via, text: text, textTruncated: truncated,
                       state: state, repliedUnixMs: replied, reply: reply, read: read,
                       needsYou: needsYou)
    }

    private func batch(_ alias: String?, _ entries: [PromptLogEntry],
                       hasOlder: Bool = false) -> PromptLogMachineBatch {
        PromptLogMachineBatch(machineAlias: alias, machineLabel: alias ?? "Home", entries: entries,
                              hasOlder: hasOlder)
    }

    private func agent(_ pane: String, terminal: String, machine: String? = nil) throws -> AgentInfo {
        let machineField = machine.map { #","machine_id":"\#($0)""# } ?? ""
        return try JSONDecoder().decode(AgentInfo.self, from: Data(
            #"{"pane_id":"\#(pane)","terminal_id":"\#(terminal)"\#(machineField)}"#.utf8))
    }

    /// The board: w1:p1 (t1) and w1:p2 (t2) here, pi/w9:p1 on the saved machine pi, whose
    /// terminal the board qualifies (`pi/t1`) while pi's own log names it `t1`.
    private func board() throws -> [AgentInfo] {
        [try agent("w1:p1", terminal: "t1"), try agent("w1:p2", terminal: "t2"),
         try agent("pi/w9:p1", terminal: "pi/t1", machine: "pi")]
    }

    /// Each logged reply its own drawn turn: no two compete.
    private func chatOf(_ pane: String) -> PromptLogSeenChat {
        PromptLogSeenChat(paneID: pane) { [$0.id] }
    }

    private func ids(_ items: [PromptLogItem]) -> [String] { items.map(\.id) }

    private func said(_ id: String, _ ts: UInt64, _ text: String,
                      origin: TranscriptOrigin = .mine,
                      author: TranscriptAuthor = .owner) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ts, kind: .user(text: text, author: author, origin: origin))
    }

    private func answer(_ id: String, _ ts: UInt64, _ text: String, final: Bool = true) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ts, kind: .reply(text: text, final: final))
    }

    /// The chat over `transcript` drawing its entries from the one with id `first` through
    /// the one with id `last` (all by default), as the chat draws a window of its rows.
    private func chatOver(_ transcript: [TranscriptEntry], from first: String? = nil,
                          through last: String? = nil, pane: String = "w1:p1") -> PromptLogSeenChat {
        let lower = first.flatMap { id in transcript.firstIndex { $0.id == id } } ?? 0
        let upper = last.flatMap { id in transcript.firstIndex { $0.id == id } } ?? transcript.count - 1
        let drawn = Set(transcript[lower...upper].map(\.id))
        return seenChat(pane, transcript, drawn: drawn)
    }

    /// The chat over `transcript` with `drawn` on screen, laid out from that transcript under
    /// the composer's current cover.
    private func seenChat(_ pane: String, _ transcript: [TranscriptEntry],
                          drawn: Set<String>) -> PromptLogSeenChat {
        let sample = PromptLogRowSample(revision: 7, cover: 0, taken: 0)
        return PromptLogSeenChat(paneID: pane, entries: transcript, revision: 7, cover: 0,
                                 drawnReplies: Dictionary(uniqueKeysWithValues: drawn.map { ($0, sample) }),
                                 now: PromptLogAutoRead.seenDwell)
    }

    /// The reply rows the app's chat draws for `entries` (`TranscriptGrouping.turns`).
    private func drawnOf(_ entries: [TranscriptEntry]) -> Set<String> {
        Set(TranscriptGrouping.turns(entries).flatMap(\.items).compactMap { item -> String? in
            if case .reply(let id, _, _) = item { return id }
            return nil
        })
    }

    /// An app prompt that replied: created at T, its completion `replied` (hours after any turn
    /// here by default), herdr's preview of its turn's reply "done" by default.
    private func logged(_ text: String?, reply: String? = "done", via: PromptLogVia = .chat,
                        author: PromptLogAuthor = .owner, created: UInt64 = T,
                        replied: UInt64 = T + 4 * 3_600_000) -> PromptLogEntry {
        entry("logged", created: created, via: via, author: author, text: text, replied: replied,
              reply: reply)
    }

    private func shown(_ entries: [TranscriptEntry], _ prompt: PromptLogEntry,
                       drawn: Set<String>? = nil) -> Bool {
        !PromptLogReplyMatch.drawnTurns(entries, entry: prompt, drawn: drawn ?? drawnOf(entries)).isEmpty
    }

    // MARK: - Which chat, which replies

    func testOnlyTheShownChatsAgentsFinishedUnreadReplies() throws {
        let agents = try board()
        var auto = PromptLogAutoRead()
        let batches = [
            batch(nil, [
                entry("mine"),
                entry("read", read: true),
                entry("open", state: .working),
                entry("asks", state: .working, needsYou: true),
                entry("queued", state: .queued),
                entry("other", pane: "w1:p2", terminal: "t2"),
                // Moved to another workspace: its terminal finds the agent shown, not its old pane.
                entry("moved", state: .stopped, pane: "w0:p7"),
            ]),
            // The same ids on a saved machine are its own agents': pi's t1 is the board's pi/t1.
            batch("pi", [entry("mine")]),
            // And another saved machine's t1 is neither.
            batch("mac", [entry("mine")]),
        ]
        XCTAssertEqual(ids(auto.next(chatOf("w1:p1"), batches: batches, agents: agents)), ["|mine", "|moved"])
        var federated = PromptLogAutoRead()
        XCTAssertEqual(ids(federated.next(chatOf("pi/w9:p1"), batches: batches, agents: agents)), ["pi|mine"])
        let onPi = PromptLogItem(entry: entry("mine"), machineAlias: "pi", machineLabel: "pi")
        XCTAssertEqual(onPi.openPaneID(in: agents), "pi/w9:p1")
        XCTAssertNil(PromptLogItem(entry: entry("mine"), machineAlias: "mac", machineLabel: "mac")
            .matchedAgent(in: agents))
    }

    func testRowsLaidOutBeforeTheTranscriptChangedProveNothing() throws {
        let T = Self.T
        // r1 was progress on screen at revision 3; the update to 4 made it final ("Done.") and
        // may have pushed it off screen: only rows laid out at 4 show its final words.
        let final = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done.")]
        let b = entry("b", created: T + 1_000, replied: T + 120_000, reply: "Done.")
        func marks(drawnAt: Int) throws -> [String] {
            try marked(PromptLogSeenChat(paneID: "w1:p1", entries: final, revision: 4, cover: 0,
                                         drawnReplies: ["r1": PromptLogRowSample(revision: drawnAt, cover: 0, taken: 0)],
                                         now: 1), [b])
        }
        XCTAssertEqual(try marks(drawnAt: 3), [])
        XCTAssertEqual(try marks(drawnAt: 4), ["|b"])
    }

    func testARowSampledUnderAnotherComposerCoverProvesNothing() throws {
        let T = Self.T
        // r1 was found exposed with the composer covering 40 pt; the composer has since grown to
        // 300 pt and r1 has not reported again: it may sit behind the composer now.
        let transcript = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done.")]
        let b = entry("b", created: T + 1_000, replied: T + 120_000, reply: "Done.")
        let sample = PromptLogRowSample(revision: 4, cover: 40, taken: 0)
        XCTAssertFalse(sample.isCurrent(revision: 4, cover: 300), "the cover changed since")
        XCTAssertFalse(sample.isCurrent(revision: 5, cover: 40), "the transcript changed since")
        XCTAssertTrue(sample.isCurrent(revision: 4, cover: 40))
        func marks(cover: Double) throws -> [String] {
            try marked(PromptLogSeenChat(paneID: "w1:p1", entries: transcript, revision: 4, cover: cover,
                                         drawnReplies: ["r1": sample], now: 1), [b])
        }
        XCTAssertEqual(try marks(cover: 300), [])
        XCTAssertEqual(try marks(cover: 40), ["|b"])
    }

    // MARK: - Dwell

    /// r1's chat: one prompt, its final reply "Done.", and the log entry it answers.
    private func dwellChat(_ samples: [String: PromptLogRowSample], revision: Int = 4, cover: Double,
                           headerCover: Double = 0, since: Double = -.infinity, now: Double) -> PromptLogSeenChat {
        let T = Self.T
        let transcript = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done.")]
        return PromptLogSeenChat(paneID: "w1:p1", entries: transcript, revision: revision, cover: cover,
                                 headerCover: headerCover, drawnReplies: samples, since: since, now: now)
    }

    private var dwellEntry: PromptLogEntry {
        entry("b", created: Self.T + 1_000, replied: Self.T + 120_000, reply: "Done.")
    }

    func testASampleTakenBeforeTheCoverIsPublishedIsNotSeen() throws {
        // The reviewer's order: r1 is sampled exposed under cover 0 at t=10, and the store
        // reads at once, before the composer's 310 pt is published.
        let early = PromptLogRowSample(revision: 4, cover: 0, taken: 10)
        let atOnce = dwellChat(["r1": early], cover: 0, now: 10)
        XCTAssertEqual(try marked(atOnce, [dwellEntry]), [], "read at the sample's own moment")
        XCTAssertTrue(atOnce.drawsNothing)
        XCTAssertEqual(atOnce.pendingUntil, 10.5)
        // Then 310 pt is published: the sample is stale, however long it waits.
        let covered = dwellChat(["r1": early], cover: 310, now: 20)
        XCTAssertEqual(try marked(covered, [dwellEntry]), [])
        XCTAssertNil(covered.pendingUntil)
        XCTAssertFalse(early.isSeen(revision: 4, cover: 310, now: 20))
    }

    /// Review of #1114: the header floats over the chat, so a row sampled exposed under no header
    /// (or another header height) proves nothing once the page's header covers the chat's top.
    func testARowSampledUnderAnotherHeaderCoverProvesNothing() throws {
        let bare = PromptLogRowSample(revision: 4, cover: 0, headerCover: 0, taken: 10)
        let underHeader = dwellChat(["r1": bare], cover: 0, headerCover: 106, now: 20)
        XCTAssertEqual(try marked(underHeader, [dwellEntry]), [])
        XCTAssertNil(underHeader.pendingUntil)
        XCTAssertFalse(bare.isSeen(revision: 4, cover: 0, headerCover: 106, now: 20))
        // Sampled under the header it now has, it is seen after the dwell.
        let current = PromptLogRowSample(revision: 4, cover: 0, headerCover: 106, taken: 10)
        XCTAssertEqual(try marked(dwellChat(["r1": current], cover: 0, headerCover: 106, now: 20), [dwellEntry]),
                       ["|b"])
    }

    func testACurrentSampleIsSeenOnlyAfterTheDwell() throws {
        let sample = PromptLogRowSample(revision: 4, cover: 0, taken: 10)
        XCTAssertFalse(sample.isSeen(revision: 4, cover: 0, now: 10.49))
        XCTAssertTrue(sample.isSeen(revision: 4, cover: 0, now: 10.5))
        XCTAssertTrue(sample.isSeen(revision: 4, cover: 0, now: 11))
        XCTAssertEqual(try marked(dwellChat(["r1": sample], cover: 0, now: 10.49), [dwellEntry]), [])
        XCTAssertEqual(try marked(dwellChat(["r1": sample], cover: 0, now: 10.5), [dwellEntry]), ["|b"])
        // The chat shown (or its turns or cover changed) after the sample restarts the dwell.
        XCTAssertEqual(try marked(dwellChat(["r1": sample], cover: 0, since: 10.3, now: 10.6), [dwellEntry]), [])
        XCTAssertEqual(try marked(dwellChat(["r1": sample], cover: 0, since: 10.3, now: 10.81), [dwellEntry]), ["|b"])
    }

    func testAChangeDuringTheDwellNeedsAFullNewDwell() throws {
        let first = PromptLogRowSample(revision: 4, cover: 0, taken: 0)
        // At 0.4 s the revision moves to 5 (or the cover to 40) and r1 is sampled again.
        for (revision, cover) in [(5, 0.0), (4, 40.0)] {
            let again = PromptLogRowSample(revision: revision, cover: cover, taken: 0.4)
            XCTAssertFalse(first.isSeen(revision: revision, cover: cover, now: 0.5), "the old sample is stale")
            for (now, want) in [(0.5, [String]()), (0.89, []), (0.91, ["|b"])] {
                let chat = dwellChat(["r1": again], revision: revision, cover: cover, since: 0.4, now: now)
                XCTAssertEqual(try marked(chat, [dwellEntry]), want, "\(revision) \(cover) at \(now)")
            }
        }
    }

    func testTheRefreshReadUsesTheSameEligibility() throws {
        // A log refresh reads the chat directly (no queued read): the same reducer input
        // gates it, so a young sample still waits and a stale one never counts.
        let agents = try board()
        let batches = [batch(nil, [dwellEntry])]
        let young = PromptLogRowSample(revision: 4, cover: 0, taken: 10)
        var auto = PromptLogAutoRead()
        XCTAssertEqual(ids(auto.next(dwellChat(["r1": young], cover: 0, now: 10.2), batches: batches,
                                     agents: agents)), [])
        XCTAssertEqual(ids(auto.next(dwellChat(["r1": young], cover: 310, now: 11), batches: batches,
                                     agents: agents)), [])
        XCTAssertEqual(ids(auto.next(dwellChat(["r1": young], cover: 0, now: 10.5), batches: batches,
                                     agents: agents)), ["|b"])
    }

    func testNothingIsSeenUnderAPresentationOrOutOfView() {
        func seen(_ showing: Bool, _ front: Bool, _ active: Bool, covered: Bool) -> Bool {
            PromptLogChatVisibility.seen(showingChat: showing, inFront: front, appActive: active,
                                         covered: covered)
        }
        XCTAssertTrue(seen(true, true, true, covered: false))
        XCTAssertFalse(seen(true, true, true, covered: true), "a sheet over the chat")
        XCTAssertFalse(seen(false, true, true, covered: false), "the terminal or topics shown")
        XCTAssertFalse(seen(true, false, true, covered: false), "another pane in front")
        XCTAssertFalse(seen(true, true, false, covered: false), "the app not active")
    }

    func testARowShowsOnlyWhereTheComposerDoesNotCoverIt() {
        // A 600 pt scroll view; the expanded composer covers its bottom 200 pt (400..<600).
        func shows(_ top: Double, _ bottom: Double, cover: Double) -> Bool {
            PromptLogSeenViewport.exposes(rowTop: top, rowBottom: bottom, visibleTop: 0,
                                          visibleBottom: 600, headerCover: 0, composerCover: cover)
        }
        XCTAssertFalse(shows(450, 550, cover: 200), "fully behind the composer")
        XCTAssertFalse(shows(400, 600, cover: 200), "flush with the composer's top")
        XCTAssertTrue(shows(350, 450, cover: 200), "partly above the composer")
        XCTAssertTrue(shows(450, 550, cover: 0), "the composer collapsed")
        XCTAssertTrue(shows(450, 550, cover: -10), "no negative cover")
        XCTAssertFalse(shows(-100, 0, cover: 0), "above the scroll view")
        XCTAssertFalse(shows(650, 700, cover: 0), "below the scroll view")
        XCTAssertFalse(shows(300, 300, cover: 0), "an empty row")
    }

    /// Review of #1114: the page's header floats over the chat's top 106 pt; a short reply
    /// resting under it (18..<42) is not on screen, one reaching below it is.
    func testARowShowsOnlyWhereTheHeaderDoesNotCoverIt() {
        func shows(_ top: Double, _ bottom: Double, header: Double) -> Bool {
            PromptLogSeenViewport.exposes(rowTop: top, rowBottom: bottom, visibleTop: 0,
                                          visibleBottom: 600, headerCover: header, composerCover: 0)
        }
        XCTAssertFalse(shows(18, 42, header: 106), "fully under the header")
        XCTAssertFalse(shows(60, 106, header: 106), "flush with the header's bottom edge")
        XCTAssertTrue(shows(90, 140, header: 106), "partly below the header")
        XCTAssertTrue(shows(18, 42, header: 0), "no header floats over the chat")
        XCTAssertTrue(shows(18, 42, header: -10), "no negative cover")
        XCTAssertFalse(PromptLogSeenViewport.exposes(rowTop: 0, rowBottom: 600, visibleTop: 0, visibleBottom: 600,
                                                     headerCover: 300, composerCover: 300),
                       "the covers meet: nothing is exposed")
    }

    func testNothingShowsWhereTheComposerLeavesNoExposedSpan() {
        // The reviewer's case: a 300 pt viewport at 100..<400 and a row spanning 0..<500. A
        // composer covering 310 pt leaves the exposed span ending at 90, above the viewport.
        func shows(cover: Double) -> Bool {
            PromptLogSeenViewport.exposes(rowTop: 0, rowBottom: 500, visibleTop: 100,
                                          visibleBottom: 400, headerCover: 0, composerCover: cover)
        }
        XCTAssertFalse(shows(cover: 310), "the exposed span ends above the viewport")
        XCTAssertFalse(shows(cover: 300), "the cover equal to the viewport's height")
        XCTAssertFalse(shows(cover: 900), "the cover taller than the viewport")
        XCTAssertTrue(shows(cover: 299), "one point of the viewport exposed")
    }

    func testNothingWithoutAChatShownOrForAPaneNotOnTheBoard() throws {
        let agents = try board()
        var auto = PromptLogAutoRead()
        let batches = [batch(nil, [entry("a")])]
        XCTAssertEqual(auto.next(nil, batches: batches, agents: agents), [])
        XCTAssertEqual(auto.next(chatOf("w7:p7"), batches: batches, agents: agents), [])
        XCTAssertEqual(ids(auto.next(chatOf("w1:p1"), batches: batches, agents: agents)), ["|a"])
    }

    func testAReplyIsSentOnceWhileTheChatShowsNewlyFinishedFollowShowingAgainRetries() throws {
        let agents = try board()
        var auto = PromptLogAutoRead()
        let first = [batch(nil, [entry("a"), entry("b", state: .working)])]
        XCTAssertEqual(ids(auto.next(chatOf("w1:p1"), batches: first, agents: agents)), ["|a"])
        // In flight, or refused (still unread in the log): not sent again while the chat shows.
        XCTAssertEqual(auto.next(chatOf("w1:p1"), batches: first, agents: agents), [])
        // b finished while the chat shows: only b goes.
        let later = [batch(nil, [entry("a"), entry("b")])]
        XCTAssertEqual(ids(auto.next(chatOf("w1:p1"), batches: later, agents: agents)), ["|b"])
        // Hidden (app inactive, chat left), then shown again: what is still unread goes again.
        XCTAssertEqual(auto.next(nil, batches: later, agents: agents), [])
        XCTAssertEqual(ids(auto.next(chatOf("w1:p1"), batches: later, agents: agents)), ["|a", "|b"])
        // Another chat shown in between starts over too.
        XCTAssertEqual(auto.next(chatOf("w1:p2"), batches: later, agents: agents), [])
        XCTAssertEqual(ids(auto.next(chatOf("w1:p1"), batches: later, agents: agents)), ["|a", "|b"])
        // Marks shown over the batches leave nothing to send.
        let marked = PromptLogMark.apply([PromptLogMark(machineAlias: nil, ids: ["a", "b"])],
                                         to: ["": later[0]])
        var fresh = PromptLogAutoRead()
        XCTAssertEqual(fresh.next(chatOf("w1:p1"), batches: Array(marked.values), agents: agents), [])
    }

    func testMarksGroupOneMarkReadPerMachine() {
        let items = [
            PromptLogItem(entry: entry("b"), machineAlias: "pi", machineLabel: "Pi"),
            PromptLogItem(entry: entry("a"), machineAlias: nil, machineLabel: ""),
            PromptLogItem(entry: entry("c"), machineAlias: "pi", machineLabel: "Pi"),
        ]
        XCTAssertEqual(PromptLogAutoRead.marks(items), [
            PromptLogMark(machineAlias: nil, ids: ["a"]),
            PromptLogMark(machineAlias: "pi", ids: ["b", "c"]),
        ])
        XCTAssertEqual(PromptLogAutoRead.marks([]), [])
    }

    func testABatchMarkedReadKeepsWhetherOlderPagesAreUnread() {
        let older = batch(nil, [entry("a")], hasOlder: true)
        XCTAssertTrue(older.markingRead(["a"]).hasOlder)
        XCTAssertFalse(batch(nil, [entry("a")]).markingRead(["a"]).hasOlder)
    }

    // MARK: - Alike replies

    private func reply(_ id: String, _ created: UInt64, _ replied: UInt64, reply: String? = nil,
                       text: String = "fix the build", pane: String = "w1:p1",
                       terminal: String = "t1", read: Bool = false) -> PromptLogEntry {
        entry(id, created: created, pane: pane, terminal: terminal, text: text, replied: replied,
              reply: reply ?? cut, read: read)
    }

    private func marked(_ chat: PromptLogSeenChat, _ entries: [PromptLogEntry],
                        hasOlder: Bool = false) throws -> [String] {
        var auto = PromptLogAutoRead()
        return ids(auto.next(chat, batches: [batch(nil, entries, hasOlder: hasOlder)], agents: try board()))
    }

    func testRepliesWithTheSamePreviewStayUnreadUnlessTheDrawnTurnsNeedThem() throws {
        let T = Self.T
        // Long replies that differ only past herdr's 512-byte cut. Two queued copies of a
        // prompt, the log reporting the second before the chat draws its turn: the one drawn
        // turn could be either's, read or not, so neither is marked.
        let oneTurn = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "\(cut) first")]
        let a = reply("a", T, T + 60_000), b = reply("b", T + 1_000, T + 120_000)
        XCTAssertEqual(try marked(chatOver(oneTurn), [a, b]), [])
        XCTAssertEqual(try marked(chatOver(oneTurn), [reply("a", T, T + 60_000, read: true), b]), [])
        // An earlier message of that turn sharing the preview: still one turn, not two.
        let progress = [said("u1", T + 2_000, "fix the build"), answer("i1", T + 10_000, "\(cut) so far"),
                        answer("r1", T + 30_000, "\(cut) first"), said("u2", T + 40_000, "fix the build"),
                        answer("r2", T + 50_000, "\(cut) second")]
        XCTAssertEqual(try marked(chatOver(progress, from: "u1", through: "r1"), [a, b]), [])
        // A transcript lagging the log: the turn's last loaded row is progress herdr marks
        // nonfinal, its answer (a's, other words) not loaded yet. Matching b's preview proves nothing.
        let lagging = [said("u1", T + 2_000, "fix the build"),
                       answer("p1", T + 10_000, "\(cut) so far", final: false)]
        XCTAssertEqual(try marked(chatOver(lagging), [
            reply("a", T, T + 60_000, reply: "Fixed: two imports.", read: true), b]), [])
        // Once both turns are drawn there is a turn for each: both are read.
        let twoTurns = oneTurn + [said("u2", T + 40_000, "fix the build"), answer("r2", T + 50_000, "\(cut) second")]
        XCTAssertEqual(try marked(chatOver(twoTurns), [reply("a", T, T + 35_000), b]), ["|a", "|b"])
        // a (read) can only be the first turn, b (read) either, c only the second; a and b
        // account for both, so c, not in the chat, stays unread.
        let readA = reply("a", T, T + 35_000, read: true), readB = reply("b", T + 1_000, T + 60_000, read: true)
        XCTAssertEqual(try marked(chatOver(twoTurns), [readA, readB, reply("c", T + 39_000, T + 120_000)]), [])
        // A separate run of the prompt minutes earlier, read, can't be the drawn turn: the unread
        // one is marked whether or not the earlier run is drawn too.
        let runs = oneTurn + [said("u2", T + 240_000, "fix the build"), answer("r2", T + 270_000, "\(cut) second")]
        let earlier = reply("a", T, T + 60_000, read: true), later = reply("b", T + 200_000, T + 300_000)
        XCTAssertEqual(try marked(chatOver(runs, from: "u2"), [earlier, later]), ["|b"])
        XCTAssertEqual(try marked(chatOver(runs), [earlier, later]), ["|b"])
        // Another agent's reply, or another prompt's in the same pane, can't be the drawn turn.
        let otherAgent = reply("c", T + 1_000, T + 120_000, pane: "w1:p2", terminal: "t2", read: true)
        let otherPrompt = reply("d", T + 1_000, T + 120_000, text: "write the release notes")
        XCTAssertEqual(try marked(chatOver(oneTurn), [a, otherAgent, otherPrompt]), ["|a"])
        // A short preview proves the same text, not the same turn: two copies both answered
        // "Done." over one drawn turn are both left unread; with both turns drawn, both go.
        let done = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done.")]
        let doneA = reply("a", T, T + 60_000, reply: "Done."), doneB = reply("b", T + 1_000, T + 120_000, reply: "Done.")
        XCTAssertEqual(try marked(chatOver(done), [doneA, doneB]), [])
        XCTAssertEqual(try marked(chatOver(done), [reply("a", T, T + 60_000, reply: "Done.", read: true), doneB]), [])
        let bothDone = done + [said("u2", T + 40_000, "fix the build"), answer("r2", T + 50_000, "Done.")]
        XCTAssertEqual(try marked(chatOver(bothDone), [reply("a", T, T + 35_000, reply: "Done."), doneB]), ["|a", "|b"])
        // One decision reads each entry's turns once, however many alike entries there are;
        // forty copies over two drawn turns can't all be proven, so none is.
        var reads = 0
        let twice = chatOver(twoTurns)
        let counting = PromptLogSeenChat(paneID: "w1:p1") { shown in
            reads += 1
            return twice.turns(shown)
        }
        let copies = (0..<40).map { reply("m\($0)", T + UInt64($0), T + 120_000) }
        XCTAssertEqual(try marked(counting, copies), [])
        XCTAssertEqual(reads, 40)
    }

    func testAChatThatHasNotLandedMarksNothingAndALaterOneDoes() throws {
        let agents = try board()
        var auto = PromptLogAutoRead()
        let batches = [batch(nil, [entry("a"), entry("b", created: 9_000)])]
        var landed = false
        let chat = PromptLogSeenChat(paneID: "w1:p1") { landed && $0.id == "a" ? ["u"] : [] }
        // Opening, timed out or failed: the transcript holds no reply yet, so none is taken (nor spent).
        XCTAssertEqual(auto.next(chat, batches: batches, agents: agents), [])
        // A read landed holding only reply a: b, not in the transcript, stays unread.
        landed = true
        XCTAssertEqual(ids(auto.next(chat, batches: batches, agents: agents)), ["|a"])
        XCTAssertEqual(auto.next(chat, batches: batches, agents: agents), [])
    }

    // MARK: - Older pages

    func testAReplyWhoseDrawnTurnAnEntryOnAnUnreadOlderPageCouldOwnStaysUnread() throws {
        let T = Self.T
        let transcript = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done.")]
        let chat = seenChat("w1:p1", transcript, drawn: ["r1"])
        let b = entry("b", created: T + 1_000, replied: T + 120_000, reply: "Done.")
        // The whole log loaded: b alone could be the drawn turn.
        XCTAssertEqual(try marked(chat, [b]), ["|b"])
        // Older pages unread (or refused): a read copy there could own that turn.
        XCTAssertEqual(try marked(chat, [b], hasOlder: true), [])
        // A loaded entry of the agent finished before b was sent: every older one finished before it.
        let earlier = entry("z", created: T - 100_000, text: "lint", replied: T - 50_000, read: true)
        XCTAssertEqual(try marked(chat, [b, earlier], hasOlder: true), ["|b"])
        // Another agent's finished entry says nothing of this agent's older prompts.
        let elsewhere = entry("z", created: T - 100_000, pane: "w1:p2", terminal: "t2", text: "lint",
                              replied: T - 50_000, read: true)
        XCTAssertEqual(try marked(chat, [b, elsewhere], hasOlder: true), [])
    }

    func testAnOlderPageEntryCompetingThroughALoadedOneLeavesAReplyUnread() throws {
        // The agent took X, lint, B, then I: X's and B's turns are drawn, both answered "Done.";
        // I's has not loaded. X (on the older page) could own only the first turn, B (read)
        // either, I only the second; lint finished between the two turns' starts, before I was sent.
        let T = Self.T
        let transcript = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done."),
                          said("ul", T + 31_000, "lint"), answer("rl", T + 40_000, "Clean."),
                          said("u2", T + 50_000, "fix the build"), answer("r2", T + 60_000, "Done.")]
        let chat = seenChat("w1:p1", transcript, drawn: ["r1", "rl", "r2"])
        func done(_ id: String, _ created: UInt64, _ replied: UInt64, text: String = "fix the build",
                  reply: String = "Done.", read: Bool = false) -> PromptLogEntry {
            entry(id, created: created, text: text, replied: replied, reply: reply, read: read)
        }
        let x = done("x", T, T + 30_000, read: true)
        let lint = done("l", T + 500, T + 40_000, text: "lint", reply: "Clean.", read: true)
        let b = done("b", T + 1_000, T + 60_000, read: true), i = done("i", T + 45_000, T + 90_000)
        // The whole log: X and B account for both turns, so I stays unread; so it does from the
        // page without X, as B's first turn is one X could own.
        XCTAssertEqual(try marked(chat, [i, b, lint, x]), [])
        XCTAssertEqual(try marked(chat, [i, b, lint], hasOlder: true), [])
        // A loaded entry finished before B's earliest turn: no older entry competes, and I alone
        // could be the second turn (the whole log agrees).
        let z = done("z", T - 100_000, T - 50_000, text: "lint", reply: "Clean.", read: true)
        XCTAssertEqual(try marked(chat, [i, b, lint, z], hasOlder: true), ["|i"])
        XCTAssertEqual(try marked(chat, [i, b, lint, z, done("x", T - 200_000, T - 150_000, read: true)]), ["|i"])
    }

    func testManyEntriesSharingOneDrawnTurnAreLinkedOnceEach() throws {
        // 400 unread copies could own the one drawn turn, older pages unread: one connected set,
        // none marked read.
        let copies = (0..<400).map {
            entry("c\($0)", created: 1_000 + UInt64($0), replied: 900_000, reply: "Done.")
        }
        let chat = PromptLogSeenChat(paneID: "w1:p1") { _ in ["u1"] }
        XCTAssertEqual(try marked(chat, copies, hasOlder: true), [])
        // The linking walks the shared turn's sharer list once rather than once per member
        // (160,000 visits): counted by the items' key reads.
        var visits = 0
        let sets = PromptLogAutoRead.sharedSets(copies, key: { copy -> String in
            visits += 1
            return copy.id
        }, turns: { _ in ["u1"] })
        XCTAssertEqual(sets.map(\.count), [copies.count])
        XCTAssertLessThan(visits, 5 * copies.count)
    }

    // MARK: - Drawn turns

    func testNoReplyOutsideTheDrawnWindow() {
        let T = Self.T
        let entries = [said("u", T + 500, "hi"), answer("r", T + 1_000, "done")]
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(entries, entry: logged("hi"), drawn: ["u"]), [])
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(entries, entry: logged("hi"), drawn: ["u", "r"]), ["u"])
    }

    func testAnOtherOriginTurnIsNeverTheOwnersReply() {
        // A script ran `run lint`, the owner typed it within 15 s; the log has the owner's
        // completion, the drawn transcript only the script's turn, explicitly "other" (#899).
        let T = Self.T
        let script = [said("s", T + 500, "run lint", origin: .other), answer("r", T + 1_000, "ok")]
        let drawn: Set<String> = ["s", "r"]
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(script, entry: logged("run lint", reply: "ok"), drawn: drawn), [])
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(script, entry: logged("run lint", reply: "ok", via: .terminal),
                                                      drawn: drawn), [])
        // Unmarked (this app reads no "mine"): the owner's, typed or sent.
        let unmarked = [said("s", T + 500, "run lint"), answer("r", T + 1_000, "ok")]
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(unmarked, entry: logged("run lint", reply: "ok"), drawn: drawn), ["s"])
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(unmarked, entry: logged("run lint", reply: "ok", via: .terminal),
                                                      drawn: drawn), ["s"])
        // A guest's prompt, which herdr brokers and marks other, may carry it; never the owner's turn.
        let guest = [said("s", T + 500, "run lint", origin: .other, author: .guest(name: "Alex")), answer("r", T + 1_000, "ok")]
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(guest, entry: logged("run lint", reply: "ok", author: .guest),
                                                      drawn: drawn), ["s"])
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(guest, entry: logged("run lint", reply: "ok"), drawn: drawn), [])
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(unmarked, entry: logged("run lint", reply: "ok", author: .guest),
                                                      drawn: drawn), [])
    }

    func testAFederatedPanesChatKeepsTheLegacyRule() throws {
        let T = Self.T
        let transcript = [said("u1", T + 2_000, "fix the build"), answer("r1", T + 30_000, "Done.")]
        let chat = seenChat("pi/w9:p1", transcript, drawn: ["r1"])
        for via in [PromptLogVia.chat, .terminal] {
            var auto = PromptLogAutoRead()
            let typed = entry("b", created: T + 1_000, via: via, replied: T + 120_000, reply: "Done.")
            XCTAssertEqual(ids(auto.next(chat, batches: [batch("pi", [typed])], agents: try board())), ["pi|b"])
        }
        let other = [said("u1", T + 2_000, "fix the build", origin: .other), answer("r1", T + 30_000, "Done.")]
        var auto = PromptLogAutoRead()
        XCTAssertEqual(auto.next(seenChat("pi/w9:p1", other, drawn: ["r1"]),
                                 batches: [batch("pi", [entry("b", created: T + 1_000,
                                                              replied: T + 120_000, reply: "Done.")])],
                                 agents: try board()), [])
    }

    func testALoadedReplyAboveTheDrawnWindowShowsOnceTheWindowRevealsIt() {
        let T = Self.T
        let entries = [said("it", T + 2_000, "run the tests"), answer("r", T + 30_000, "All green."),
                       said("next", T + 90_000, "now lint")]
        let prompt = logged("run the tests", reply: "All green.", replied: T + 60_000)
        XCTAssertFalse(shown(entries, prompt, drawn: ["next"]))
        XCTAssertTrue(shown(entries, prompt, drawn: ["r", "next"]))
    }

    func testALoggedReplyShowsOnceADrawnReplyInItsTurnHasItsExactPreview() {
        let T = Self.T
        let full = "\n All green:\n  12 passed, 0 failed.\n"
        let entries = [said("it", T + 2_000, "run the tests"), answer("r", T + 30_000, full)]
        func done(_ reply: String?) -> PromptLogEntry {
            logged("run the tests", reply: reply, replied: T + 60_000)
        }
        XCTAssertTrue(shown(entries, done("All green:\n  12 passed, 0 failed.")))
        // No preview, another reply's words, a short reply that only begins this one, or the
        // same words indented otherwise: not shown.
        for other in [nil, "Two tests failed.", "All green:", "All green: 12 passed, 0 failed."] {
            XCTAssertFalse(shown(entries, done(other)), String(describing: other))
        }
        // The transcript still loading the turn's reply shows nothing yet.
        XCTAssertFalse(shown(Array(entries.prefix(1)), done("All green:\n  12 passed, 0 failed.")))
        // A long reply proves itself by its first 512 bytes, cut as herdr cuts it.
        let long = String(repeating: "é", count: 255) + "€ and the rest"
        XCTAssertTrue(PromptLogReplyMatch.preview(long).unicodeScalars
            .elementsEqual(String(repeating: "é", count: 255).unicodeScalars))
        XCTAssertTrue(shown([entries[0], answer("r", T + 30_000, long)], done(String(repeating: "é", count: 255))))
        // A decomposed é is another reply to herdr, though Swift's == calls it the same.
        let decomposed = String(repeating: "e\u{301}", count: 10)
        XCTAssertFalse(shown([entries[0], answer("r", T + 30_000, String(repeating: "é", count: 10))], done(decomposed)))
        // A leading U+FEFF is no whitespace to herdr: it stays in the preview and takes its 3 bytes.
        let bom = "\u{feff}" + String(repeating: "a", count: 509) + "bcd"
        XCTAssertEqual(PromptLogReplyMatch.preview(bom), "\u{feff}" + String(repeating: "a", count: 509))
        let bomEntries = [entries[0], answer("r", T + 30_000, bom)]
        XCTAssertTrue(shown(bomEntries, done("\u{feff}" + String(repeating: "a", count: 509))))
        XCTAssertFalse(shown(bomEntries, done(String(repeating: "a", count: 509))))
        // A reply the chat doesn't draw proves nothing, whatever herdr kept of it.
        XCTAssertFalse(shown(bomEntries, done("\u{feff}" + String(repeating: "a", count: 509)), drawn: ["it"]))
        // A padded reply previews by its ends: the run between its words stays whole.
        XCTAssertEqual(PromptLogReplyMatch.preview("a" + String(repeating: " ", count: 32_000) + "b "),
                       "a" + String(repeating: " ", count: 511))
    }

    func testAReplyPreviewIsHerdrsOver500SeededReplies() {
        var rand = Mulberry32(seed: 0x512)
        let parts: [String] = ["a", " ", "\n", "é", "€", "😀", "\u{a0}", "\u{3000}", "\u{85}", "\u{feff}"]
        // Rust's str::trim strips Unicode White_Space: U+0085 too, never U+FEFF.
        let space: Set<UInt32> = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000, 0x2001,
                                  0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A,
                                  0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
        for _ in 0..<500 {
            var reply = ""
            for _ in 0..<rand.next(400) { reply += parts[rand.next(parts.count)] }
            var trimmed = Array(reply.unicodeScalars)
            while let first = trimmed.first, space.contains(first.value) { trimmed.removeFirst() }
            while let last = trimmed.last, space.contains(last.value) { trimmed.removeLast() }
            let preview = Array(PromptLogReplyMatch.preview(reply).unicodeScalars)
            let bytes = preview.reduce(0) { $0 + UTF8.width($1) }
            XCTAssertTrue(trimmed.starts(with: preview), reply)
            XCTAssertLessThanOrEqual(bytes, 512)
            // Nothing more fits: the next whole char would pass 512 bytes.
            if preview.count < trimmed.count {
                XCTAssertGreaterThan(bytes + UTF8.width(trimmed[preview.count]), 512, reply)
            }
        }
    }

    func testAReplyAfterAHandoverCompactionOrTurnEndIsNotThePrompts() {
        let T = Self.T
        let boundaries = [
            TranscriptEntry(id: "relay", tsMs: T + 20_000, kind: .relay(TranscriptRelay(
                from: "a topic", direction: .toInbox, text: "from the topic"))),
            TranscriptEntry(id: "summary", tsMs: T + 20_000, kind: .summary(text: "compacted")),
            TranscriptEntry(id: "stop", tsMs: T + 20_000, kind: .turnEnd(status: .aborted, error: nil)),
            TranscriptEntry(id: "end", tsMs: T + 20_000, kind: .turnEnd(status: .done, error: nil)),
        ]
        for boundary in boundaries {
            let entries = [said("it", T + 2_000, "run the tests"), boundary, answer("r", T + 25_000, "done")]
            XCTAssertFalse(shown(entries, logged("run the tests", reply: "done", replied: T + 60_000),
                                 drawn: ["it", "r"]), boundary.id)
        }
    }

    func testALogNewerThanTheTranscriptMarksNothingTheTranscriptDoesntShow() {
        // Two prompts queued with the same words. The transcript holds only the first answer;
        // the log already reports the second finished (stopped: no preview), or answered otherwise.
        let T = Self.T
        let entries = [said("first", T + 1_000, "run the tests"), answer("r1", T + 30_000, "All green.")]
        XCTAssertFalse(shown(entries, logged("run the tests", reply: nil, created: T + 500, replied: T + 63_000)))
        XCTAssertFalse(shown(entries, logged("run the tests", reply: "Two tests failed.", created: T + 500,
                                             replied: T + 63_000)))
        // A repeated terminal prompt borrows nothing either: the preview is its own run's.
        let terminal = [said("one", T - 45_000, "cargo test"), answer("r", T - 40_000, "ok"),
                        said("two", T + 20_000, "cargo test")]
        XCTAssertFalse(shown(terminal, logged("cargo test", reply: "3 failed", via: .terminal, replied: T + 30_000)))
    }

    func testARepeatStartedAfterTheEntryFinishedLeavesItsSeenReplyReadable() {
        let T = Self.T
        let entries = [said("first", T + 1_000, "run the tests"), answer("r1", T + 20_000, "All green."),
                       said("again", T + 240_000, "run the tests"), answer("r2", T + 250_000, "Two tests failed.")]
        XCTAssertTrue(shown(entries, logged("run the tests", reply: "All green.", replied: T + 30_000)))
        // A turn started after the entry finished is never its turn, even with matching words.
        XCTAssertFalse(shown(entries, logged("run the tests", reply: "Two tests failed.", replied: T + 30_000)))
    }

    func testATerminalPromptNearTheEpochDoesNotWrap() {
        // created - 60 s would underflow an unsigned stamp: the turn window still starts at 0.
        let entries = [said("u", 30_000, "hi"), answer("r", 40_000, "done")]
        let prompt = entry("t", created: 20_000, via: .terminal, text: "hi", replied: 50_000, reply: "done")
        XCTAssertEqual(PromptLogReplyMatch.earliestTurnStart(prompt), -40_000)
        XCTAssertEqual(PromptLogReplyMatch.drawnTurns(entries, entry: prompt, drawn: ["r"]), ["u"])
    }

    // MARK: - Seeded property pass

    /// Read once seen marks a prompt only when its own reply's words are drawn, in a turn of its
    /// prompt's words started within its window: over 300 seeded transcripts, logs (some read,
    /// some with older pages unread) and drawn windows, through the whole decision.
    func testReadOnceSeenOnlyMarksARepliesWhoseTurnTheChatShowsOver300SeededTranscripts() throws {
        let T = Self.T
        let agents = try board()
        var rand = Mulberry32(seed: 0x2768)
        // Short replies herdr keeps whole, some beginning others, some differing in indentation.
        let words = ["run the tests", "go"]
        let answers = ["Done.", "Done. Only the unit tests ran.", "if x:\n    y()\nz()", "if x:\n    y()\n    z()"]
        var drawnMatches = 0
        var marked = 0
        for round in 0..<300 {
            var entries: [TranscriptEntry] = []
            var prompts: [PromptLogEntry] = []
            var ts = T
            var n = 0
            func next() -> String {
                n += 1
                return "e\(n)"
            }
            for turn in 0..<(1 + rand.next(8)) {
                // Queued prompts follow each other within seconds; others minutes apart.
                ts += 1_000 + UInt64(rand.next(rand.next(2) == 1 ? 5_000 : 120_000))
                let kind = rand.next(5), text = words[rand.next(words.count)]
                switch kind {
                case 3:
                    entries.append(TranscriptEntry(id: next(), tsMs: ts, kind: .relay(TranscriptRelay(
                        from: "Inbox", direction: .toTopic, text: "handover"))))
                case 4:
                    entries.append(TranscriptEntry(id: next(), tsMs: ts, kind: .summary(text: "handover")))
                default:
                    entries.append(said(next(), ts, text))
                }
                let start = ts
                if rand.next(2) == 1 {
                    ts += 500
                    entries.append(TranscriptEntry(id: next(), tsMs: ts, kind: .thinking(text: "step")))
                }
                var reply: String?
                if rand.next(5) == 0 {
                    ts += 500
                    entries.append(TranscriptEntry(id: next(), tsMs: ts, kind: .turnEnd(status: .aborted, error: nil)))
                } else if rand.next(4) != 0 {
                    let text = rand.next(4) != 0 ? answers[rand.next(answers.count)] : "answer \(round).\(turn)"
                    ts += 500
                    entries.append(answer(next(), ts, text))
                    reply = text
                }
                guard kind < 3 else { continue }
                // Terminal logs land anywhere in the slop; an app prompt is logged as sent and may
                // wait queued for minutes, behind earlier prompts with the same words.
                let terminal = rand.next(2) == 0
                let created = terminal
                    ? start - 59_000 + UInt64(rand.next(118_000))
                    : start - UInt64(rand.next(3) == 0 ? rand.next(240_000) : rand.next(5_000))
                let logText: String? = terminal && rand.next(4) == 0 ? nil : text
                prompts.append(entry("p\(prompts.count)", created: created, via: terminal ? .terminal : .chat,
                                     text: logText, replied: ts + UInt64(rand.next(3_000)), reply: reply,
                                     read: rand.next(4) == 0))
            }
            // A window of the transcript: older pages not loaded, newer turns not read yet.
            let from = rand.next(entries.count)
            let loaded = Array(entries[from..<(from + 1 + rand.next(entries.count - from))])
            // The chat groups every loaded entry, then draws one window of those rows: the
            // newest, or more revealed above them.
            let rows = TranscriptGrouping.turns(loaded).flatMap { turn in
                (turn.prompt.map { [$0.id] } ?? []) + turn.items.map(\.id)
            }
            let replies = drawnOf(loaded)
            let drawn = replies.intersection(rows[rand.next(rows.count)...])
            for prompt in prompts where shown(loaded, prompt, drawn: drawn) {
                drawnMatches += 1
                XCTAssertTrue(proven(prompt, loaded, drawn), "round \(round) \(prompt.id)")
            }
            var auto = PromptLogAutoRead()
            let chat = seenChat("w1:p1", loaded, drawn: drawn)
            let log = [batch(nil, prompts, hasOlder: rand.next(3) == 0)]
            for item in auto.next(chat, batches: log, agents: agents) {
                marked += 1
                XCTAssertTrue(item.entry.canMarkRead)
                XCTAssertTrue(proven(item.entry, loaded, drawn), "round \(round) \(item.entry.id)")
            }
        }
        // The pass proves something only if answered prompts do get marked.
        XCTAssertGreaterThan(drawnMatches, 60)
        XCTAssertGreaterThan(marked, 30)
    }

    /// The proof, by a walk of its own: a drawn final reply that is the entry's preview, in the
    /// turn of a prompt of the entry's author with its words (or, textless, stamped within the
    /// slop of its creation), stamped from the entry's earliest turn start to its completion.
    private func proven(_ prompt: PromptLogEntry, _ loaded: [TranscriptEntry], _ drawn: Set<String>) -> Bool {
        guard let reply = prompt.reply, let replied = prompt.repliedUnixMs else { return false }
        var start: TranscriptEntry?
        for entry in loaded {
            switch entry.kind {
            case .user, .relay, .summary, .turnEnd:
                start = entry
            case .reply(let text, let final):
                guard drawn.contains(entry.id), final, text == reply,
                      let start, case .user(let said, .owner, let origin) = start.kind, origin != .other,
                      Int64(start.tsMs) >= PromptLogReplyMatch.earliestTurnStart(prompt),
                      start.tsMs <= replied else { continue }
                if let words = prompt.text {
                    if said == words { return true }
                } else if abs(Int64(start.tsMs) - Int64(prompt.createdUnixMs)) <= PromptLogReplyMatch.stampSlopMs {
                    return true
                }
            default:
                break
            }
        }
        return false
    }
}

/// mulberry32, as desktop's seeded tests draw: every bit of the 32-bit state mixes into each draw.
private struct Mulberry32 {
    var seed: UInt32

    mutating func next(_ bound: Int) -> Int {
        guard bound > 0 else { return 0 }
        seed = seed &+ 0x6D2B_79F5
        var t = (seed ^ (seed >> 15)) &* (1 | seed)
        t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
        return Int((t ^ (t >> 14)) % UInt32(bound))
    }
}
