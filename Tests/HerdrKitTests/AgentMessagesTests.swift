import Foundation
import XCTest
@testable import HerdrKit

final class AgentMessagesTests: XCTestCase {

    // MARK: - Helpers

    private func part(_ id: String, from: String, text: String, kind: String = "message") -> String {
        "message \(id) [\(kind)] thread \(id) from \(from); gitmoot message show \(id): \(text)"
    }

    private func note(_ id: String, tsMs: UInt64 = 1_000, parts: [String]) -> TranscriptEntry {
        TranscriptEntry(
            id: id,
            tsMs: tsMs,
            kind: .note(TranscriptNote(
                source: .gitmoot,
                title: "Gitmoot",
                from: nil,
                body: "gitmoot reply event for org-reply:me: \(parts.joined(separator: ". "))"
            ))
        )
    }

    private func step(_ id: String, tsMs: UInt64 = 2_000, sent: [TranscriptSentMessage]) -> TranscriptEntry {
        TranscriptEntry(
            id: id,
            tsMs: tsMs,
            kind: .step(TranscriptStep(
                tool: "bash",
                intent: "Send message",
                status: .ok,
                messagesSent: sent
            ))
        )
    }

    private func rowsOf(_ entries: [TranscriptEntry], folded: Bool = false) -> [AgentMessageOutput<TranscriptItem>] {
        let turns = TranscriptGrouping.turns(entries)
        var inputs: [AgentMessageInput<TranscriptItem>] = []
        for turn in turns {
            for item in turn.items {
                switch item {
                case .note(let id, let tsMs, let note) where note.source == .gitmoot:
                    inputs.append(.agentNote(id: id, tsMs: tsMs, note: note))
                case .work(let work):
                    inputs.append(.work(steps: work.steps, payload: item))
                default:
                    inputs.append(.other(item))
                }
            }
        }
        return AgentMessages.rows(inputs, folded: folded)
    }

    // MARK: - Decoding messages_sent

    func testStepDecodesWithWithoutAndOddMessagesSent() throws {
        let json = """
        {
          "entries": [
            {
              "id": "s1",
              "ts_ms": 1000,
              "kind": "step",
              "tool": "bash",
              "intent": "Reply",
              "status": "ok",
              "messages_sent": [
                {
                  "id": "201",
                  "to": "isim",
                  "reply_to": "101",
                  "no_answer_needed": true,
                  "text": "Done.",
                  "text_truncated": true
                },
                {
                  "id": 202,
                  "to": "jarvis",
                  "reply_to": 102
                }
              ]
            },
            {
              "id": "s2",
              "ts_ms": 2000,
              "kind": "step",
              "tool": "read",
              "intent": "Read file",
              "status": "ok"
            },
            {
              "id": "s3",
              "ts_ms": 3000,
              "kind": "step",
              "tool": "bash",
              "intent": "Odd shape",
              "status": "ok",
              "messages_sent": "not-an-array"
            },
            {
              "id": "s4",
              "ts_ms": 4000,
              "kind": "step",
              "tool": "bash",
              "intent": "Mixed odd elements",
              "status": "ok",
              "messages_sent": [
                null,
                42,
                {"to": "missing-id"},
                {"id": "205", "to": "fleetup", "no_answer_needed": "weird", "text_truncated": 1, "text": "Kept"}
              ]
            }
          ]
        }
        """
        let page = try JSONDecoder().decode(AgentTranscriptPage.self, from: Data(json.utf8))
        XCTAssertEqual(page.entries.count, 4)

        guard case .step(let s1) = page.entries[0].kind else { return XCTFail("expected step s1") }
        XCTAssertEqual(s1.messagesSent, [
            TranscriptSentMessage(
                id: "201",
                to: "isim",
                replyTo: "101",
                text: "Done.",
                textTruncated: true
            ),
            TranscriptSentMessage(
                id: "202",
                to: "jarvis",
                replyTo: "102",
                text: nil,
                textTruncated: false
            ),
        ])

        guard case .step(let s2) = page.entries[1].kind else { return XCTFail("expected step s2") }
        XCTAssertEqual(s2.messagesSent, [])

        guard case .step(let s3) = page.entries[2].kind else { return XCTFail("expected step s3") }
        XCTAssertEqual(s3.messagesSent, [])

        guard case .step(let s4) = page.entries[3].kind else { return XCTFail("expected step s4") }
        XCTAssertEqual(s4.messagesSent, [
            TranscriptSentMessage(
                id: "205",
                to: "fleetup",
                replyTo: nil,
                text: "Kept",
                textTruncated: false
            ),
        ])

        // Carried onto TranscriptStepRow with step timestamp
        let turns = TranscriptGrouping.turns([page.entries[0]])
        guard case .work(let work) = turns.first?.items.first else { return XCTFail("expected work") }
        XCTAssertEqual(work.steps.first?.tsMs, 1000)
        XCTAssertEqual(work.steps.first?.messagesSent, s1.messagesSent)
    }

    // MARK: - agentMessageRows

    func testAnswerPlacedUnderItsMessageAndUnloadedReplyBecomesSentRow() {
        let rows = rowsOf([
            note("n1", parts: [
                part("101", from: "isim", text: "First."),
                part("102", from: "isim", text: "Second."),
                part("103", from: "jarvis", text: "Third."),
            ]),
            step("s1", sent: [
                TranscriptSentMessage(id: "201", to: "isim", replyTo: "101", text: "Yes."),
                TranscriptSentMessage(id: "202", to: "fleetup", text: "Please look."),
                TranscriptSentMessage(id: "203", to: "other", replyTo: "999", text: "Late."),
            ]),
        ])

        XCTAssertEqual(rows.count, 3)
        guard case .messages(let messages) = rows[0] else { return XCTFail("expected messages row") }
        guard case .other(.work) = rows[1] else { return XCTFail("expected work row") }
        guard case .sent(let sent) = rows[2] else { return XCTFail("expected sent row") }

        // The answer to 101 stands between 101 and 102 even though isim wrote both.
        XCTAssertEqual(messages.exchanges.count, 3)
        XCTAssertEqual(messages.exchanges[0].from, "isim")
        XCTAssertEqual(messages.exchanges[0].messages.map(\.id), ["101"])
        XCTAssertEqual(messages.exchanges[0].answers.map(\.id), ["201"])

        XCTAssertEqual(messages.exchanges[1].from, "isim")
        XCTAssertEqual(messages.exchanges[1].messages.map(\.id), ["102"])
        XCTAssertEqual(messages.exchanges[1].answers.map(\.id), [])

        XCTAssertEqual(messages.exchanges[2].from, "jarvis")
        XCTAssertEqual(messages.exchanges[2].messages.map(\.id), ["103"])
        XCTAssertEqual(messages.exchanges[2].answers.map(\.id), [])

        XCTAssertEqual(sent.id, "sent:s1")
        XCTAssertEqual(sent.items.map(\.id), ["202", "203"])
    }

    func testUnknownSenderNeverUsesJoinedSendersAndNeverGroupsWithNamedOrOtherUnknown() {
        let body = """
        gitmoot reply event for org-reply:me: New inbox activity; 3 messages: 701, 702, 703. \
        message 701 [message] thread 701 from fleetup; gitmoot message show 701: Ready. \
        message 702 [message] thread 702 from herdrup-ci; gitmoot message show 702: Green.
        Message IDs: 701, 702, 703, 704. Read with `gitmoot message show 701`, `gitmoot message show 702`, `gitmoot message show 703`, `gitmoot message show 704`.
        """
        let entry = TranscriptEntry(
            id: "n-mixed",
            tsMs: 1_000,
            kind: .note(TranscriptNote(
                source: .gitmoot,
                title: "gitmoot reply event",
                from: nil,
                body: body,
                messageIDs: ["701", "702", "703", "704"]
            ))
        )

        let rows = rowsOf([entry])
        XCTAssertEqual(rows.count, 1)
        guard case .messages(let row) = rows[0] else { return XCTFail("expected messages row") }

        // 701 (fleetup), 702 (herdrup-ci), 703 (unknown), 704 (unknown) -> 4 separate exchanges!
        XCTAssertEqual(row.exchanges.count, 4)
        XCTAssertEqual(row.exchanges[0].from, "fleetup")
        XCTAssertEqual(row.exchanges[1].from, "herdrup-ci")
        XCTAssertEqual(row.exchanges[2].from, "")
        XCTAssertEqual(row.exchanges[2].messages.map(\.id), ["703"])
        XCTAssertEqual(row.exchanges[3].from, "")
        XCTAssertEqual(row.exchanges[3].messages.map(\.id), ["704"])

        // A message known only by its number is never quiet, whatever the first one in the note is.
        let mixed = TranscriptEntry(id: "n9", tsMs: 1_000, kind: .note(TranscriptNote(
            source: .gitmoot, title: "Gitmoot", from: nil,
            body: "gitmoot reply event for org-reply:me: "
                + part("801", from: "ci", text: "Built.", kind: "message, no answer needed"),
            messageIDs: ["801", "802"]
        )))
        guard case .messages(let loud) = rowsOf([mixed]).first else { return XCTFail("802 must stay visible") }
        XCTAssertEqual(loud.exchanges.flatMap { $0.messages.map(\.id) }, ["802"])

        XCTAssertEqual(AgentMessages.shownName(""), "Another agent")
        XCTAssertEqual(AgentMessages.shownName("@system"), "Gitmoot")
    }

    func testNoteSenderNamesItsOnlyMessageNeverOneOfSeveral() {
        func senders(_ ids: [String]) -> [String] {
            AgentMessages.incomingMessages(from: TranscriptNote(
                source: .gitmoot, title: "Gitmoot", from: "ci", body: "New inbox activity.", messageIDs: ids
            )).map(\.from)
        }
        XCTAssertEqual(senders(["901"]), ["ci"])
        XCTAssertEqual(senders(["901", "902"]), ["", ""])
    }

    func testMessageNamedInTwoNotesDrawsReplyOnceUnderLatestNoteBeforeReply() {
        // Case A: n1 and n2 both name 101 before s1 replies -> reply appears ONLY under n2.
        let rowsA = rowsOf([
            note("n1", tsMs: 1_000, parts: [part("101", from: "isim", text: "Ping.")]),
            note("n2", tsMs: 2_000, parts: [part("101", from: "isim", text: "Ping.")]),
            step("s1", tsMs: 3_000, sent: [
                TranscriptSentMessage(id: "201", to: "isim", replyTo: "101", text: "Pong."),
            ]),
        ])
        XCTAssertEqual(rowsA.count, 3)
        guard case .messages(let a0) = rowsA[0],
              case .messages(let a1) = rowsA[1] else { return XCTFail("expected two message rows") }
        XCTAssertEqual(a0.exchanges[0].answers, [])
        XCTAssertEqual(a1.exchanges[0].answers.map(\.id), ["201"])

        // Case B: n1 names 101, s1 replies, then n2 names 101 again -> reply appears ONLY under n1.
        let rowsB = rowsOf([
            note("n1", tsMs: 1_000, parts: [part("101", from: "isim", text: "Ping.")]),
            step("s1", tsMs: 2_000, sent: [
                TranscriptSentMessage(id: "201", to: "isim", replyTo: "101", text: "Pong."),
            ]),
            note("n2", tsMs: 3_000, parts: [part("101", from: "isim", text: "Ping.")]),
        ])
        XCTAssertEqual(rowsB.count, 3)
        guard case .messages(let b0) = rowsB[0],
              case .messages(let b2) = rowsB[2] else { return XCTFail("expected message rows at 0 and 2") }
        XCTAssertEqual(b0.exchanges[0].answers.map(\.id), ["201"])
        XCTAssertEqual(b2.exchanges[0].answers, [])
    }

    func testNeighbouringQuietUpdatesFoldAndAnsweredQuietStaysInFull() {
        let quiet = "message, no answer needed"
        let rows = rowsOf([
            note("n1", parts: [
                part("1", from: "ci", text: "Built.", kind: quiet),
                part("2", from: "isim", text: "Question?"),
            ]),
            note("n2", parts: [
                part("3", from: "@system", text: "Alert.", kind: "notification"),
            ]),
            note("n3", parts: [
                part("4", from: "ci", text: "Answered.", kind: quiet),
            ]),
            step("s1", sent: [
                TranscriptSentMessage(id: "9", to: "ci", replyTo: "4"),
            ]),
            note("n4", parts: [
                part("5", from: "ci", text: "Later.", kind: quiet),
            ]),
        ])

        XCTAssertEqual(rows.count, 5)
        guard case .messages(let r0) = rows[0] else { return XCTFail("row 0") }
        guard case .quiet(let r1) = rows[1] else { return XCTFail("row 1") }
        guard case .messages(let r2) = rows[2] else { return XCTFail("row 2") }
        guard case .other(.work) = rows[3] else { return XCTFail("row 3") }
        guard case .quiet(let r4) = rows[4] else { return XCTFail("row 4") }

        XCTAssertEqual(r0.id, "n1")
        XCTAssertEqual(r1.id, "quiet:n1")
        XCTAssertEqual(r1.items.map(\.message.id), ["1", "3"])
        XCTAssertEqual(r2.id, "n3")
        XCTAssertEqual(r2.exchanges.first?.answers.map(\.id), ["9"])
        XCTAssertEqual(r4.id, "n4")
        XCTAssertEqual(r4.items.map(\.message.id), ["5"])

        let allIDs = [r0.id, r1.id, r2.id, "s1", r4.id]
        XCTAssertEqual(Set(allIDs).count, allIDs.count)
    }

    func testRowIDsAndQuietOpenStateSurviveRefresh() {
        let quiet = "message, no answer needed"
        let n1 = note("n1", tsMs: 1_000, parts: [part("1", from: "ci", text: "First.", kind: quiet)])
        let n2 = note("n2", tsMs: 2_000, parts: [part("2", from: "ci", text: "Second.", kind: quiet)])

        // Open quiet row containing [1, 2]
        let initialRows = rowsOf([n1, n2])
        guard case .quiet(let initialQuiet) = initialRows.first else { return XCTFail("expected quiet row") }
        XCTAssertEqual(initialQuiet.id, "n1")

        var expanded: Set<String> = []
        XCTAssertFalse(initialQuiet.isOpen(in: expanded))
        initialQuiet.toggleOpen(in: &expanded)
        XCTAssertTrue(initialQuiet.isOpen(in: expanded))

        // Refresh 1: first item ("1") gets an answer and leaves the quiet row -> row id becomes "n2".
        let afterAnswer = rowsOf([
            n1,
            n2,
            step("s1", tsMs: 3_000, sent: [TranscriptSentMessage(id: "9", to: "ci", replyTo: "1", text: "Noted.")]),
        ])
        guard case .quiet(let quietAfterAnswer) = afterAnswer[1] else { return XCTFail("expected quiet row at 1") }
        XCTAssertEqual(quietAfterAnswer.id, "n2")
        XCTAssertTrue(quietAfterAnswer.isOpen(in: expanded), "quiet row must stay open when first item leaves")

        // Refresh 2: an older quiet note "n0" is paged in before "n1" -> row id becomes "n0".
        let n0 = note("n0", tsMs: 500, parts: [part("0", from: "ci", text: "Earlier.", kind: quiet)])
        let afterOlder = rowsOf([n0, n1, n2])
        guard case .quiet(let quietAfterOlder) = afterOlder.first else { return XCTFail("expected quiet row") }
        XCTAssertEqual(quietAfterOlder.id, "n0")
        XCTAssertTrue(quietAfterOlder.isOpen(in: expanded), "quiet row must stay open when older item prepends")

        // Toggling closes all items in the expanded quiet row.
        quietAfterOlder.toggleOpen(in: &expanded)
        XCTAssertFalse(quietAfterOlder.isOpen(in: expanded))

        // Stable exchange identity when a reply arrives for message 101 in [101, 102]:
        let twoFromOne = note("n10", parts: [
            part("101", from: "isim", text: "First."),
            part("102", from: "isim", text: "Second."),
        ])
        guard case .messages(let beforeReply) = rowsOf([twoFromOne]).first else { return XCTFail("messages") }
        guard case .messages(let afterReply) = rowsOf([
            twoFromOne,
            step("s10", sent: [TranscriptSentMessage(id: "201", to: "isim", replyTo: "101", text: "Yes.")]),
        ]).first else { return XCTFail("messages") }
        XCTAssertEqual(beforeReply.exchanges[0].id, afterReply.exchanges[0].id)
    }

    // MARK: - Cut detection & folding

    func testCutDetectionOnlyOnSingleEllipsisCharacterNotThreeDots() {
        let rows = rowsOf([
            note("n1", parts: [
                part("1", from: "a", text: "Cut in the mid…"),
                part("2", from: "a", text: "Whole."),
                part("3", from: "a", text: "Author trailing..."),
                part("4", from: "a", text: "Last one, whole"),
            ]),
        ])
        guard case .messages(let row) = rows.first else { return XCTFail("expected messages row") }
        let msgs = row.exchanges[0].messages
        XCTAssertEqual(msgs.count, 4)
        XCTAssertEqual(msgs[0].text, "Cut in the…")
        XCTAssertEqual(msgs[0].truncated, true)
        XCTAssertEqual(msgs[1].text, "Whole.")
        XCTAssertEqual(msgs[1].truncated, false)
        // Three ASCII dots belong to the author: keep the last word and do NOT mark truncated.
        XCTAssertEqual(msgs[2].text, "Author trailing...")
        XCTAssertEqual(msgs[2].truncated, false)
        XCTAssertEqual(msgs[3].text, "Last one, whole")
        XCTAssertEqual(msgs[3].truncated, false)
    }

    func testFoldedTextCutsAtWordBeyond160AndLeavesShorterWhole() {
        let longText = String(repeating: "word ", count: 60)
        let folded = AgentMessages.foldedText(longText)
        XCTAssertTrue(folded.folded)
        XCTAssertTrue(folded.text.hasSuffix("word…"))
        XCTAssertLessThanOrEqual(folded.text.count, AgentMessages.foldAt + 1)

        let barelyLong = String(repeating: "x", count: 160)
        let kept = AgentMessages.foldedText(barelyLong)
        XCTAssertFalse(kept.folded)
        XCTAssertEqual(kept.text, barelyLong)

        let overLimit = String(repeating: "x", count: 161)
        let cutHard = AgentMessages.foldedText(overLimit)
        XCTAssertTrue(cutHard.folded)
        XCTAssertEqual(cutHard.text, String(repeating: "x", count: 120) + "…")
    }

    func testTaskMarkInWordsAloneIsQuietAndWithTextHeadsTheText() {
        let rows = rowsOf([
            note("n1", parts: [part("1", from: "isim", text: "[org:directive-ack id=7 by=isim]")]),
            step("s1", sent: [TranscriptSentMessage(id: "9", to: "ci", text: "Go.")]),
            note("n2", parts: [part("2", from: "isim", text: "[org:directive-done id=7 by=isim] Both runs are green.")]),
        ])
        XCTAssertEqual(rows.count, 4)
        guard case .quiet(let quietRow) = rows[0] else { return XCTFail("expected quiet row") }
        guard case .other(.work) = rows[1] else { return XCTFail("expected work row") }
        guard case .sent = rows[2] else { return XCTFail("expected sent row") }
        guard case .messages(let doneRow) = rows[3] else { return XCTFail("expected messages row") }

        XCTAssertEqual(AgentMessages.quietSummary(for: quietRow.items), "isim accepted the task")

        let doneText = doneRow.exchanges[0].messages[0].text ?? ""
        XCTAssertEqual(
            AgentMessages.withoutMark(doneText),
            AgentMessageWithoutMark(mark: "Finished the task", text: "Both runs are green.")
        )

        // A mark that asks for something is never folded away into a quiet update.
        let bareDirective = rowsOf([
            note("n3", parts: [part("3", from: "isim", text: "[org:directive id=7 by=isim]")]),
        ])
        XCTAssertEqual(bareDirective.count, 1)
        guard case .messages(let directiveRow) = bareDirective[0] else { return XCTFail("bare directive must stay a normal bubble") }
        XCTAssertEqual(
            AgentMessages.withoutMark(directiveRow.exchanges[0].messages[0].text ?? ""),
            AgentMessageWithoutMark(mark: "New task", text: "")
        )

        let bareEscalate = rowsOf([
            note("n4", parts: [part("4", from: "isim", text: "[org:escalate to=me from=isim]")]),
        ])
        XCTAssertEqual(bareEscalate.count, 1)
        guard case .messages(let escalateRow) = bareEscalate[0] else { return XCTFail("bare escalate must stay a normal bubble") }
        XCTAssertEqual(
            AgentMessages.withoutMark(escalateRow.exchanges[0].messages[0].text ?? ""),
            AgentMessageWithoutMark(mark: "Needs a decision", text: "")
        )

        // A quiet message that only happens to say the same words is no mark.
        let plainQuiet = rowsOf([
            note("n5", parts: [part("5", from: "isim", text: "New task", kind: "message, no answer needed")]),
        ])
        guard case .quiet(let plainQuietRow) = plainQuiet.first else { return XCTFail("expected quiet row") }
        XCTAssertEqual(AgentMessages.quietSummary(for: plainQuietRow.items), "1 quiet update")

        // Only a mark at the start is one; a text that names a mark stays whole.
        XCTAssertEqual(
            AgentMessages.withoutMark("See [org:directive-ack id=7 by=isim] above"),
            AgentMessageWithoutMark(mark: nil, text: "See [org:directive-ack id=7 by=isim] above")
        )
        // Unknown kind is dropped without words.
        XCTAssertEqual(
            AgentMessages.withoutMark("[org:something-new to=me] Hello"),
            AgentMessageWithoutMark(mark: nil, text: "Hello")
        )
        // Two quiet mark-only items still use the plural count summary.
        let twoQuiet = rowsOf([
            note("q1", parts: [part("10", from: "profiler", text: "[org:directive-ack id=1 by=profiler]")]),
            note("q2", parts: [part("11", from: "isim", text: "[org:directive-delivered id=1]")]),
        ])
        guard case .quiet(let combinedQuiet) = twoQuiet.first else { return XCTFail("expected combined quiet row") }
        XCTAssertEqual(AgentMessages.quietSummary(for: combinedQuiet.items), "2 quiet updates")
    }

    func testGoesOnOnlyForSameNamedSenderWithoutAnswersWithinFiveMinutes() {
        func at(_ noteID: String, msgID: String, from: String, text: String, minutes: UInt64) -> TranscriptEntry {
            note(noteID, tsMs: 1_000_000 + minutes * 60_000, parts: [part(msgID, from: from, text: text)])
        }
        func goesOnFlags(_ entries: [TranscriptEntry]) -> [Bool] {
            rowsOf(entries).map { row in
                if case .messages(let msg) = row { return msg.goesOn }
                return false
            }
        }
        let one = at("n1", msgID: "1", from: "isim", text: "One.", minutes: 0)
        XCTAssertEqual(goesOnFlags([one, at("n2", msgID: "2", from: "isim", text: "Two.", minutes: 1)]), [false, true])
        XCTAssertEqual(goesOnFlags([one, at("n2", msgID: "2", from: "ci", text: "Two.", minutes: 1)]), [false, false])
        XCTAssertEqual(goesOnFlags([one, at("n2", msgID: "2", from: "isim", text: "Two.", minutes: 9)]), [false, false])
        // An answer attached to the row above resets goesOn even when the two message rows are adjacent.
        let answered = rowsOf([
            one,
            at("n2", msgID: "2", from: "isim", text: "Two.", minutes: 1),
            step("s1", tsMs: 1_090_000, sent: [TranscriptSentMessage(id: "r1", to: "isim", replyTo: "1", text: "Got it.")]),
        ])
        let answeredGoesOn = answered.compactMap { row -> Bool? in
            if case .messages(let msg) = row { return msg.goesOn }
            return nil
        }
        XCTAssertEqual(answeredGoesOn, [false, false])

        // A long run names its sender again once 5 minutes have passed since the name was last
        // drawn (not since the message before); a row drawn first in a window names its sender.
        let run = rowsOf([
            one,
            at("n2", msgID: "2", from: "isim", text: "More.", minutes: 3),
            at("n3", msgID: "3", from: "isim", text: "More.", minutes: 6),
            at("n4", msgID: "4", from: "isim", text: "More.", minutes: 9),
        ])
        func namesShown(_ rows: [AgentMessageOutput<TranscriptItem>]) -> [Bool] {
            rows.map { row in
                if case .messages(let msg) = row { return !msg.goesOn }
                return false
            }
        }
        XCTAssertEqual(namesShown(run), [true, false, true, false])
        guard case .messages(let second) = run[1] else { return XCTFail("expected a messages row") }
        XCTAssertFalse(second.namingSender().goesOn)
    }

    func testSearchReadsEachMessageOnceAndItsNoteOnlyWhenNothingWasRead() {
        let rows = rowsOf([
            note("n1", parts: [part("1", from: "isim", text: "The zebra is green.")]),
            step("s1", sent: [TranscriptSentMessage(id: "r1", to: "isim", replyTo: "1", text: "Good.")]),
        ])
        guard case .messages(let row) = rows.first else { return XCTFail("expected a messages row") }
        XCTAssertEqual(row.searchText.components(separatedBy: "zebra").count, 2, "one hit for one word on screen")
        XCTAssertTrue(row.searchText.contains("isim"))
        XCTAssertTrue(row.searchText.contains("Good."))

        let unread = AgentMessagesRow(
            id: "n2", tsMs: 1,
            note: TranscriptNote(source: .gitmoot, title: "Gitmoot", from: nil, body: "message 2 is waiting"),
            exchanges: [AgentMessageExchange(from: "isim", messages: [
                AgentIncomingMessage(id: "2", from: "isim", text: nil, truncated: false, quiet: false),
            ])]
        )
        XCTAssertTrue(unread.searchText.contains("message 2 is waiting"))
    }

    func testAKeptReaderGivesTheSameRowsAndReadsAChangedNoteAgain() {
        func input(_ text: String) -> [AgentMessageInput<Int>] {
            [.agentNote(id: "n1", tsMs: 1, note: TranscriptNote(
                source: .gitmoot, title: "Gitmoot", from: nil,
                body: "gitmoot reply event for org-reply:me: \(part("1", from: "isim", text: text))"))]
        }
        let reader = AgentNoteReader()
        for text in ["First words.", "First words.", "Second words."] {
            XCTAssertEqual(AgentMessages.rows(input(text), reader: reader), AgentMessages.rows(input(text)))
        }
    }

    func testOnlyNewBubblesAndAnswersAnimateWhenEarlierMessageIsAnswered() {
        let two = note("n1", parts: [
            part("5", from: "ci", text: "One."),
            part("6", from: "ci", text: "Two."),
        ])
        guard case .messages(let before) = rowsOf([two]).first else {
            return XCTFail("expected initial messages row")
        }
        guard case .messages(let after) = rowsOf([
            two,
            step("s1", sent: [TranscriptSentMessage(id: "9", to: "ci", replyTo: "5", text: "Three.")]),
        ]).first else {
            return XCTFail("expected answered messages row")
        }
        // Message 6 moved to its own exchange because 5 was answered, but 6 already stood.
        XCTAssertEqual(after.exchanges.count, 2)
        XCTAssertEqual(after.exchanges[1].messages.map(\.id), ["6"])
        let arrived = AgentMessages.arrivedPartKeys(before: before, after: after)
        XCTAssertEqual(arrived, [AgentMessages.answerPartKey(noteID: "n1", answerID: "9")])
        XCTAssertFalse(arrived.contains(AgentMessages.bubblePartKey(noteID: "n1", message: after.exchanges[1].messages[0])))

        // A genuinely new incoming message joining the same note does count as arrived.
        let three = note("n1", parts: [
            part("5", from: "ci", text: "One."),
            part("6", from: "ci", text: "Two."),
            part("7", from: "ci", text: "New."),
        ])
        guard case .messages(let withNew) = rowsOf([three]).first else {
            return XCTFail("expected expanded messages row")
        }
        XCTAssertEqual(
            AgentMessages.arrivedPartKeys(before: before, after: withNew),
            [AgentMessages.bubblePartKey(noteID: "n1", message: withNew.exchanges[0].messages[2])]
        )
    }

    func testOnlyRowsAfterLastStoodRowCountAsArrived() {
        let rows = ["a", "b", "c", "d"]
        XCTAssertEqual(AgentMessages.arrivedRowIDs(before: ["a", "b"], current: rows), ["c", "d"])
        // An older page above, and a chat just opened or replaced, move nothing.
        XCTAssertEqual(AgentMessages.arrivedRowIDs(before: ["c", "d"], current: rows), [])
        XCTAssertEqual(AgentMessages.arrivedRowIDs(before: [], current: rows), [])
        XCTAssertEqual(AgentMessages.arrivedRowIDs(before: ["z"], current: rows), [])
    }

    func testStripSenderPrefix() {
        XCTAssertEqual(AgentMessages.stripSenderPrefix("ISIM: Ready now", from: "isim"), "Ready now")
        XCTAssertEqual(AgentMessages.stripSenderPrefix("Other: Ready now", from: "isim"), "Other: Ready now")
        XCTAssertEqual(AgentMessages.stripSenderPrefix("Keep: Ready now", from: ""), "Keep: Ready now")
    }

    // MARK: - Pinned mascots

    func testPinnedMascotsMatchDesktop() {
        XCTAssertEqual(AgentMascot.forName("isim"), .drop)
        XCTAssertEqual(AgentMascot.forName("jarvis"), .herdy)
        XCTAssertEqual(AgentMascot.forName("herdrup-ci"), .cub)
    }

    // MARK: - ChatStatusLine

    func testChatStatusLineOrderAndNormalisedCheckStatus() {
        let doneItem = TranscriptPlanItem(text: "One", done: true, status: .completed)
        let pendingItem = TranscriptPlanItem(text: "Two", done: false, status: .pending)
        let inProgressItem = TranscriptPlanItem(text: "Three", done: false, status: .inProgress)
        let plan = [doneItem, pendingItem, inProgressItem]

        func check(
            _ status: TranscriptCiCheckStatus,
            failed: UInt32 = 0,
            running: UInt32 = 0
        ) -> TranscriptCiCheck {
            TranscriptCiCheck(
                id: "pr:o/r#\(status.rawValue)-\(failed)-\(running)",
                kind: .pullRequest,
                repo: "o/r",
                status: status,
                failed: failed,
                running: running
            )
        }

        func subagent(_ status: TranscriptSubagentStatus) -> TranscriptSubagent {
            TranscriptSubagent(id: "sub-\(status.rawValue)", status: status, startedMs: 1_000)
        }

        func review(_ status: TranscriptReviewStatus) -> TranscriptReview {
            TranscriptReview(runID: "rev-\(status.rawValue)", status: status, requestedMs: 1_000)
        }

        // Empty -> nil
        XCTAssertNil(ChatStatusLine.make(ChatStatusFacts(working: true, asking: false)))

        // Asking wins over everything, keeps count + failed check
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: true,
                asking: true,
                plan: plan,
                checks: [check(.failed)]
            )),
            ChatStatusLine(dot: .waiting, text: "Waiting for your answer", count: "1 of 3 · 1 check failed")
        )

        // In-progress plan item beats pending item
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(working: true, asking: false, plan: plan)),
            ChatStatusLine(dot: .working, text: "Three", count: "1 of 3")
        )

        // Idle with unfinished plan item + failed check
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: false,
                asking: false,
                plan: plan,
                checks: [check(.failed)]
            )),
            ChatStatusLine(dot: .idle, text: "Three", count: "1 of 3 · 1 check failed")
        )

        // Pending plan item when none is in_progress
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(working: true, asking: false, plan: [doneItem, pendingItem])),
            ChatStatusLine(dot: .working, text: "Two", count: "1 of 2")
        )

        // Running check with failed > 0 counts as BOTH running AND failed while other jobs still run!
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: true,
                asking: false,
                plan: [doneItem],
                checks: [check(.running, failed: 1, running: 2)]
            )),
            ChatStatusLine(dot: .working, text: "1 check running", count: "1 of 1 · 1 check failed")
        )

        // Failed rollup with running > 0 also counts as both running and failed
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: true,
                asking: false,
                checks: [check(.failed, failed: 1, running: 1)]
            )),
            ChatStatusLine(dot: .working, text: "1 check running", count: "1 check failed")
        )

        // Unknown status is NEVER counted as running or failed even if retained counters are non-zero
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: false,
                asking: false,
                plan: [doneItem],
                checks: [check(.unknown, failed: 2, running: 3)]
            )),
            ChatStatusLine(dot: .done, text: "All done", count: "1 of 1")
        )

        // Running helpers, reviews and checks
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: true,
                asking: false,
                plan: [doneItem],
                agents: [subagent(.running), subagent(.completed)],
                reviews: [review(.running), review(.approved)],
                checks: [check(.running), check(.passed), check(.unknown)]
            )),
            ChatStatusLine(dot: .working, text: "1 helper, 1 review and 1 check running", count: "1 of 1")
        )

        // All done when plan is complete and nothing is running
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(working: false, asking: false, plan: [doneItem])),
            ChatStatusLine(dot: .done, text: "All done", count: "1 of 1")
        )

        // No plan, nothing running -> idle summary of what exists
        XCTAssertEqual(
            ChatStatusLine.make(ChatStatusFacts(
                working: false,
                asking: false,
                checks: [check(.passed)]
            )),
            ChatStatusLine(dot: .idle, text: "1 check", count: "")
        )
    }

    // MARK: - Folded agent message groups

    func testFoldedRunGroupsNeighbouringAgentMessagesAndNamesWhoWrote() {
        let quiet = "message, no answer needed"
        let rows = rowsOf([
            note("n1", tsMs: 1_000, parts: [
                part("1", from: "ci", text: "One."),
                part("2", from: "isim", text: "Two.", kind: quiet),
            ]),
            note("n2", tsMs: 2_000, parts: [
                part("3", from: "ci", text: "Three."),
            ]),
            step("s1", tsMs: 3_000, sent: [
                TranscriptSentMessage(id: "9", to: "ci", replyTo: "3", text: "Thanks."),
                TranscriptSentMessage(id: "10", to: "jarvis", text: "Done."),
            ]),
            note("n3", tsMs: 4_000, parts: [
                part("4", from: "isim", text: "[org:directive-ack id=4 by=isim]"),
            ]),
        ], folded: true)

        XCTAssertEqual(rows.count, 3)
        guard case .group(let g0) = rows[0] else { return XCTFail("expected group at 0") }
        guard case .other(.work) = rows[1] else { return XCTFail("expected work at 1") }
        guard case .group(let g2) = rows[2] else { return XCTFail("expected group at 2") }

        let w0 = AgentMessages.groupWords(for: g0, own: "me")
        XCTAssertEqual(w0.count, "4 messages")
        XCTAssertEqual(w0.who, "with ci and isim")
        XCTAssertEqual(w0.faces, ["ci", "isim"])

        // What the agent wrote itself after its work joins the run that follows.
        // "with" includes senders AND recipients together, senders first.
        let w2 = AgentMessages.groupWords(for: g2, own: "me")
        XCTAssertEqual(w2.count, "2 messages")
        XCTAssertEqual(w2.who, "with isim and jarvis")
        XCTAssertEqual(w2.faces, ["isim", "jarvis"])
        XCTAssertFalse(g2.isSentOnly)

        func loneGroup(_ entries: [TranscriptEntry]) -> AgentGroupRow? {
            for row in rowsOf(entries, folded: true) {
                if case .group(let group) = row { return group }
            }
            return nil
        }
        func loneWords(_ entries: [TranscriptEntry]) -> AgentGroupWords? {
            loneGroup(entries).map { AgentMessages.groupWords(for: $0, own: "me") }
        }

        // Lone task mark keeps its words without a count.
        let loneMark = loneWords([
            note("n4", parts: [part("5", from: "isim", text: "[org:directive-ack id=4 by=isim]")]),
        ])
        XCTAssertEqual(loneMark, AgentGroupWords(faces: ["isim"], count: "", who: "isim accepted the task"))

        // More than three senders become two names "and N more".
        let fourSenders = loneWords([
            note("n5", parts: [
                part("6", from: "a", text: "1."),
                part("7", from: "b", text: "2."),
                part("8", from: "c", text: "3."),
                part("9", from: "d", text: "4."),
            ]),
        ])
        XCTAssertEqual(fourSenders, AgentGroupWords(faces: ["a", "b", "c", "d"], count: "4 messages", who: "from a, b and 2 more"))

        // Sent-only group uses "to", the agent's own face, and is flagged isSentOnly.
        let sentOnlyGroup = loneGroup([
            step("s2", sent: [TranscriptSentMessage(id: "11", to: "jarvis", text: "Done.")]),
        ])
        XCTAssertEqual(sentOnlyGroup?.isSentOnly, true)
        XCTAssertEqual(
            sentOnlyGroup.map { AgentMessages.groupWords(for: $0, own: "me") },
            AgentGroupWords(faces: ["me"], count: "1 message", who: "to jarvis")
        )
    }

    func testOpenedGroupStaysOpenWhenMessagesJoinPrependOrRedrawAndKeyedByNoteAndMessageID() {
        let n0 = note("n0", tsMs: 500, parts: [part("0", from: "fleetup", text: "Earlier.")])
        let n1 = note("n1", tsMs: 1_000, parts: [part("1", from: "ci", text: "One.")])
        let n2 = note("n2", tsMs: 2_000, parts: [part("2", from: "isim", text: "Two.")])

        guard case .group(let initial) = rowsOf([n1], folded: true).first else {
            return XCTFail("expected initial group")
        }
        var expanded: Set<String> = []
        XCTAssertFalse(initial.isOpen(in: expanded))
        initial.toggleOpen(in: &expanded)
        XCTAssertTrue(initial.isOpen(in: expanded))

        // Message joins the group: still open, only the new bubble counts as arrived.
        guard case .group(let joined) = rowsOf([n1, n2], folded: true).first else {
            return XCTFail("expected joined group")
        }
        XCTAssertTrue(joined.isOpen(in: expanded))
        XCTAssertEqual(
            AgentMessages.arrivedPartKeys(before: initial, after: joined),
            [AgentMessages.bubblePartKey(noteID: "n2", message: AgentIncomingMessage(id: "2", from: "isim", text: "Two.", truncated: false, quiet: false))]
        )

        // Earlier message is loaded before it (group id changes from n1 to n0): still open.
        guard case .group(let prepended) = rowsOf([n0, n1, n2], folded: true).first else {
            return XCTFail("expected prepended group")
        }
        XCTAssertEqual(prepended.id, "n0")
        XCTAssertTrue(prepended.isOpen(in: expanded))

        // Reminder naming the same message id "1" in a different note "n-rem" has a distinct key:
        // opening n1's group must NOT open a separate group holding n-rem.
        let reminder = note("n-rem", tsMs: 3_000, parts: [part("1", from: "ci", text: "One.")])
        guard case .group(let remGroup) = rowsOf([reminder], folded: true).first else {
            return XCTFail("expected reminder group")
        }
        XCTAssertFalse(remGroup.isOpen(in: expanded))

        // Unparsed notes (empty message id) also keep distinct keys per note id.
        let unparsedA = TranscriptEntry(id: "u1", tsMs: 100, kind: .note(TranscriptNote(source: .gitmoot, title: "Gitmoot", from: "ci", body: "Plain note A")))
        let unparsedB = TranscriptEntry(id: "u2", tsMs: 200, kind: .note(TranscriptNote(source: .gitmoot, title: "Gitmoot", from: "ci", body: "Plain note B")))
        guard case .group(let gA) = rowsOf([unparsedA], folded: true).first,
              case .group(let gB) = rowsOf([unparsedB], folded: true).first else {
            return XCTFail("expected unparsed groups")
        }
        var unparsedExpanded: Set<String> = []
        gA.toggleOpen(in: &unparsedExpanded)
        XCTAssertTrue(gA.isOpen(in: unparsedExpanded))
        XCTAssertFalse(gB.isOpen(in: unparsedExpanded))

        // Quiet fold keys also include both note id and message id.
        let q1 = AgentQuietItem(message: AgentIncomingMessage(id: "101", from: "ci", text: "Ok.", truncated: false, quiet: true), noteID: "n1", tsMs: 1, note: TranscriptNote(source: .gitmoot, title: "", from: nil, body: ""))
        let q2 = AgentQuietItem(message: AgentIncomingMessage(id: "101", from: "ci", text: "Ok.", truncated: false, quiet: true), noteID: "n2", tsMs: 2, note: TranscriptNote(source: .gitmoot, title: "", from: nil, body: ""))
        XCTAssertNotEqual(q1.openKey, q2.openKey)

        // Closing removes all message keys in the group.
        prepended.toggleOpen(in: &expanded)
        XCTAssertFalse(prepended.isOpen(in: expanded))
    }

    func testBackgroundJobWordsSayHowItEnded() {
        let lead = "Resume your work using the result below.\n"
        // Leading exit 0 (an "exit 1" further down in output does not count).
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job a (…) has completed.",
                body: "\(lead)exit 0\nexit 1\nOutput: local://1.log"
            ),
            AgentJobWords(text: "Background job finished", ending: "finished", state: .finished)
        )
        // Leading exit N > 0.
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job a (…) has completed.",
                body: "\(lead)exit 101\nerror\nOutput: proc://a/streams/0"
            ),
            AgentJobWords(text: "Background job failed", ending: "failed", state: .failed)
        )
        // Real omp notice: output, optional [took 1.2s], then [exit code N] on the last line.
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job build-ios (swift test) has completed.",
                body: "\(lead)Test Suite 'All tests' failed\n[took 1.2s]\n[exit code 1]\n"
            ),
            AgentJobWords(text: "Background job failed", ending: "failed", state: .failed)
        )
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job build-ios (swift test) has completed.",
                body: "\(lead)Test Suite 'All tests' passed\n[took 0.8s]\n[exit code 0]\n"
            ),
            AgentJobWords(text: "Background job finished", ending: "finished", state: .finished)
        )
        // Neither the job's own name nor an output that ends in dots says how it ended.
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job retry-failed (rerun failed tests) has completed.",
                body: "\(lead)all green, cleaning up…"
            ),
            AgentJobWords(text: "Background job ended", ending: "ended", state: .ended)
        )
        // The endings of real notes, and text that only talks about one.
        let one = "Background job a (x) has completed."
        let inText: [(body: String, text: String, state: AgentJobState)] = [
            ("exit 0\nprinted by the command\n\n[exit code 1]", "failed", .failed),
            ("x\n\n[exit code 1]\n\n\n[Some lines truncated to 768 bytes. Use local://1.log to read line 1 whole]", "failed", .failed),
            ("[timed out after 4s]\nnot done\n\n\n[took 4.00s]", "failed", .failed),
            ("not done\n[Command timed out after 60 seconds]", "failed", .failed),
            ("timed out after 6s\nhalf\nOutput: local://1.log", "failed", .failed),
            ("killed by TERM\nhalf\nOutput: local://1.log", "failed", .failed),
            ("cancelled\nOutput: proc://a/streams/0", "stopped", .ended),
            ("timed out after 3 tries\nOutput: local://1.log", "ended", .ended),
            ("exit 0", "finished", .finished),
            // Without the last line, the first one is what the command itself wrote.
            ("cancelled\nmore\n\n\n[took 72.10s]", "ended", .ended),
            ("timed out after 3s\nmore\n\n\n[took 72.10s]", "ended", .ended),
            ("exit 1\nmore\n\n\n[took 72.10s]", "ended", .ended),
            ("all [exit code 1] lines read\n\n[took 5.18s]", "ended", .ended),
            ("the last run ended with [exit code 1]", "ended", .ended),
            ("<task-result id=\"A\" agent=\"task\">\nno\n</task-result>", "ended", .ended),
            ("", "ended", .ended),
        ]
        for item in inText {
            XCTAssertEqual(
                AgentMessages.jobWords(title: one, body: lead + item.body),
                AgentJobWords(text: "Background job \(item.text)", ending: item.text, state: item.state), item.body)
        }
        // The server says how each job ended.
        let told: [(status: String, text: String, state: AgentJobState)] = [
            ("failed", "failed", .failed), ("completed", "finished", .finished),
            ("cancelled", "stopped", .ended), ("paused", "ended", .ended),
        ]
        for item in told {
            XCTAssertEqual(
                AgentMessages.jobWords(title: one, body: "\(lead)done", statuses: [item.status]),
                AgentJobWords(text: "Background job \(item.text)", ending: item.text, state: item.state), item.status)
        }
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "2 background jobs have completed.",
                body: "── Job a (x)\nok\n\n── Job b (y)\nok", statuses: ["cancelled", "failed"]),
            AgentJobWords(text: "2 background jobs ended, 1 failed, 1 stopped", ending: "ended", state: .failed)
        )
        // A note cut at its end does not claim success; one cut in its middle still says it.
        let long = lead + String(repeating: "x", count: 5000)
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job build-ios (swift test) has completed.",
                body: "\(long.prefix(3999))…"
            ),
            AgentJobWords(text: "Background job ended", ending: "ended", state: .ended)
        )
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "Background job build-ios (swift test) has completed.",
                body: "\(long.prefix(1999))\n…\n\(long.suffix(1983))\n[exit code 1]"
            ),
            AgentJobWords(text: "Background job failed", ending: "failed", state: .failed)
        )
        // Multiple jobs with leading exit codes.
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "2 background jobs have completed.",
                body: "── Job a (x)\nexit 0\nok\nOutput: local://1.log\n── Job b (y)\nexit 2\nno\nOutput: local://2.log"
            ),
            AgentJobWords(text: "2 background jobs finished, 1 failed", ending: "finished", state: .failed)
        )
        // Multiple jobs with trailing [took ...] and [exit code N].
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "2 background jobs have completed.",
                body: "── Job a (x)\nall green\n[took 1.1s]\n[exit code 0]\n── Job b (y)\nboom\n[took 2.4s]\n[exit code 2]"
            ),
            AgentJobWords(text: "2 background jobs finished, 1 failed", ending: "finished", state: .failed)
        )
        // Multiple jobs truncated with no failure seen -> ended.
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "2 background jobs have completed.",
                body: "── Job a (x)\nall green\n[exit code 0]\n── Job b (y)\n\(long.prefix(3950))…"
            ),
            AgentJobWords(text: "2 background jobs ended", ending: "ended", state: .ended)
        )
        // A job whose whole part was cut out is not known to be fine.
        XCTAssertEqual(
            AgentMessages.jobWords(
                title: "3 background jobs have completed.",
                body: "── Job a (x)\nexit 0\n…\n── Job c (z)\nexit 1\nOutput: local://3.log"
            ),
            AgentJobWords(text: "3 background jobs ended, 1 failed", ending: "ended", state: .failed)
        )
    }

    func testRowsAreFoundUnderTheirOldIDsOnceEarlierMessagesJoinThem() {
        let loud = note("n1", tsMs: 1_000, parts: [part("1", from: "ci", text: "One.")])
        let mark = note("n2", tsMs: 2_000, parts: [part("2", from: "isim", text: "[org:directive-ack id=4 by=isim]")])
        let earlier = note("n0", tsMs: 500, parts: [part("0", from: "isim", text: "[org:directive-ack id=3 by=isim]")])

        guard case .group(let group) = rowsOf([earlier, loud, mark], folded: true).first else {
            return XCTFail("expected a group")
        }
        XCTAssertEqual(group.id, "n0")
        XCTAssertEqual(group.rows.first { $0.rowIDs.contains("n1") }?.id, "n1")

        guard case .quiet(let quiet) = rowsOf([earlier, mark], folded: false).first else {
            return XCTFail("expected a quiet row")
        }
        XCTAssertEqual(quiet.id, "n0")
        XCTAssertTrue(quiet.rowIDs.contains("n2"))
    }

    func testFoldScrollHoldAndPlaceOfTheReadText() {
        // Closing at the chat's end follows its end again, whatever came in meanwhile.
        var hold = AgentFoldScrollHold()
        hold.begin(followingEnd: true)
        XCTAssertTrue(hold.finish(opening: false, isAtBottom: false, distanceFromBottom: 320, slack: 48))

        // Opening at the end holds place (does not jump to bottom while open), then closing within
        // fold slack resumes following the end.
        hold.begin(followingEnd: true)
        XCTAssertFalse(hold.finish(opening: true, isAtBottom: false, distanceFromBottom: 240, slack: 48))
        hold.begin(followingEnd: false)
        XCTAssertTrue(hold.finish(opening: false, isAtBottom: false, distanceFromBottom: 32, slack: 48))

        // Reader's own scroll clears the held-at-end memory.
        hold.begin(followingEnd: true)
        hold.readerScrolled()
        XCTAssertFalse(hold.finish(opening: false, isAtBottom: false, distanceFromBottom: 20, slack: 48))

        // An answer of 70 pt comes in above the part being read, at the viewport's top (100):
        // only that part's own top counts, not a part above or below it.
        func partPlace(top: Double, height: Double, groupMinY: Double) -> AgentFoldPlace {
            .part(topInGroup: top, minY: groupMinY + top, maxY: groupMinY + top + height, spacing: 8, readingTop: 100)
        }
        XCTAssertEqual(partPlace(top: 370, height: 60, groupMinY: -200).shift(since: partPlace(top: 300, height: 60, groupMinY: -210)), 70)
        XCTAssertEqual(partPlace(top: 302, height: 60, groupMinY: -200).shift(since: partPlace(top: 232, height: 60, groupMinY: -200)), 0)
        XCTAssertEqual(partPlace(top: 438, height: 60, groupMinY: -200).shift(since: partPlace(top: 368, height: 60, groupMinY: -200)), 0)
        // The gap over a part belongs to it, so there is always one part that holds the reader.
        XCTAssertTrue(partPlace(top: 304, height: 60, groupMinY: -200).holdsReader)
        XCTAssertFalse(partPlace(top: 236, height: 60, groupMinY: -200).holdsReader)

        // A reader below the whole group follows its height; one inside it does not.
        let above = AgentFoldPlace.group(height: 160, maxY: 40, readingTop: 100)
        XCTAssertEqual(AgentFoldPlace.group(height: 230, maxY: 110, readingTop: 100).shift(since: above), 70)
        let around = AgentFoldPlace.group(height: 160, maxY: 140, readingTop: 100)
        XCTAssertEqual(AgentFoldPlace.group(height: 230, maxY: 210, readingTop: 100).shift(since: around), 0)

        // A picture that begins above the text being read moves it, also with its lower part
        // still on screen. One wholly on screen only pushes what is under it.
        let cutOff = AgentFoldPlace.picture(height: 140, minY: 60, readingTop: 100)
        XCTAssertEqual(AgentFoldPlace.picture(height: 360, minY: 60, readingTop: 100).shift(since: cutOff), 220)
        let inView = AgentFoldPlace.picture(height: 140, minY: 100, readingTop: 100)
        XCTAssertEqual(AgentFoldPlace.picture(height: 360, minY: 100, readingTop: 100).shift(since: inView), 0)
    }

    // MARK: - Script tag detection

    func testHasScriptTagDetection() {
        XCTAssertTrue(WebViewPolicy.hasScriptTag(
            "<!doctype html><html><body><div id='root'></div><script>boot();</script></body></html>"
        ))
        XCTAssertTrue(WebViewPolicy.hasScriptTag(
            "<html><head><SCRIPT src='app.js'></SCRIPT></head><body><p>Static intro</p></body></html>"
        ))
        XCTAssertFalse(WebViewPolicy.hasScriptTag(
            "<html><body><h1>Report</h1><p>Static content.</p></body></html>"
        ))
        XCTAssertFalse(WebViewPolicy.hasScriptTag(
            "<html><body><!-- <script>ignored()</script> --><p>Static content.</p></body></html>"
        ))
    }
}
