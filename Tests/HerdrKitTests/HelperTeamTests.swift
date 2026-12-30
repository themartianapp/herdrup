import XCTest
@testable import HerdrKit

final class HelperTeamTests: XCTestCase {
    private func entry(_ id: String, _ kind: TranscriptEntry.Kind) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: 1_000, kind: kind)
    }

    private func said(_ id: String, _ from: String, _ text: String) -> TranscriptEntry {
        entry(id, .note(TranscriptNote(source: .other, title: "Incoming IRC message from agent `\(from)`:", body: text)))
    }

    private func teams(_ turns: [TranscriptTurn]) -> [HelperTeamRow] {
        turns.flatMap(\.items).compactMap { if case .team(let team) = $0 { return team }; return nil }
    }

    func testMessageIsReadWithoutWhatOmpTellsTheAgent() {
        func read(_ title: String, _ body: String) -> [String]? {
            HelperTeam.message(TranscriptNote(source: .other, title: title, body: body)).map { [$0.from, $0.text] }
        }
        XCTAssertEqual(read("Incoming IRC message from agent `ConnectCLI`:",
                            "All done.\n\nIf response expected, reply with `write agent://ConnectCLI`.\nMore."),
                       ["ConnectCLI", "All done."])
        XCTAssertEqual(read("Incoming IRC message from agent `Main` (reply to m-1):",
                            "Go on.\n\nSent while you waited; the wait ended.\n\nIf response expected, reply soon."),
                       ["Main", "Go on."])
        XCTAssertEqual(read("Incoming IRC message from agent `A`:", "If response expected, reply soon."), ["A", ""])
        XCTAssertNil(read("Background job x-1 (( make", "a line"))
        XCTAssertNil(HelperTeam.message(TranscriptNote(
            source: .gitmoot, title: "Incoming IRC message from agent `A`:", body: "x")))
    }

    func testMessagesShareACardUntilTheChatSaysSomethingElse() {
        let work = TranscriptEntry.Kind.step(TranscriptStep(tool: "bash", intent: "Testing", status: .ok, detail: nil))
        let entries = [
            entry("u", .user(text: "Go", author: .owner)), entry("s1", work),
            said("a1", "One", "first"), entry("s2", work), said("b1", "Two", "hello"),
            entry("s3", work), said("a2", "One", "second"),
            entry("r", .reply(text: "Both are done.", final: true)), said("a3", "One", "after"),
        ]
        let turns = TranscriptGrouping.turns(entries)
        XCTAssertEqual(teams(turns).map(\.joinedIDs), [["a1", "a2", "b1"], ["a3"]])
        XCTAssertEqual(turns[0].items.map(\.id), ["s1", "a1", "s2", "r", "a3"],
                       "one card at the first message; the work around a later message stays one group")
    }

    func testOpenHelperStaysOpenWhenAnOlderPageBringsEarlierMessages() {
        var expanded: Set<String> = []
        let late = teams(TranscriptGrouping.turns([said("a2", "One", "second")]))[0]
        late.helpers[0].setOpen(true, in: &expanded)
        let whole = teams(TranscriptGrouping.turns([said("a1", "One", "first"), said("a2", "One", "second")]))[0]
        XCTAssertTrue(whole.helpers[0].isOpen(in: expanded))
        whole.helpers[0].setOpen(false, in: &expanded)
        XCTAssertTrue(expanded.isEmpty)
    }

    func testAMatchAcrossMarkupOpensTheHelperThatSaidIt() {
        let team = teams(TranscriptGrouping.turns([
            said("a", "One", "One thing: **3 or 4 lines** before a message is cut"), said("b", "Two", "nothing"),
        ]))[0]
        for query in ["3 or 4 lines before", "thing: 3 or", "3 or 4 lines"] {
            var expanded: Set<String> = []
            team.openMatches(query: query, in: &expanded) { $0.replacingOccurrences(of: "**", with: "") }
            XCTAssertEqual(team.helpers.map { $0.isOpen(in: expanded) }, [true, false], query)
        }
    }

    func testStateComesFromTheNewestHelperOfThatName() {
        let team = teams(TranscriptGrouping.turns([said("a", "One", "x"), said("b", "Deep", "y"), said("c", "Gone", "z")]))[0]
        func agent(_ id: String, _ status: TranscriptSubagentStatus) -> TranscriptSubagent {
            TranscriptSubagent(id: id, agent: "task", label: nil, task: nil, status: status, startedMs: 0)
        }
        XCTAssertEqual(team.states([agent("One", .completed), agent("One", .running), agent("Top.Deep", .failed),
                                    agent("Top.One", .completed)]),
                       ["One": .running, "Deep": .failed], "another helper's own helper of that name is not it")
    }

    func testNoteHeading() {
        func words(_ title: String, from: String? = nil, source: TranscriptNoteSource = .other) -> String {
            TranscriptNote(source: source, title: title, from: from, body: "").heading
        }
        XCTAssertEqual(words("Late LSP diagnostics arrived after the edit returned:"), "Code check finished")
        XCTAssertEqual(words("Something happened:", from: "omp"), "Something happened · from omp")
        XCTAssertEqual(words(""), "Notice")
        XCTAssertEqual(words("Review approved:", from: "a reviewer", source: .gitmoot), "Review approved: · from a reviewer")
    }
}
