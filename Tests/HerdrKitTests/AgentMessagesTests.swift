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

    private func rowsOf(_ entries: [TranscriptEntry]) -> [AgentMessageOutput<TranscriptItem>] {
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
        return AgentMessages.rows(inputs)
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

    func testFoldedTextCutsAtWordBeyond220AndLeavesShorterWhole() {
        let longText = String(repeating: "word ", count: 60)
        let folded = AgentMessages.foldedText(longText)
        XCTAssertTrue(folded.folded)
        XCTAssertTrue(folded.text.hasSuffix("word…"))
        XCTAssertLessThanOrEqual(folded.text.count, AgentMessages.foldAt + 1)

        let barelyLong = String(repeating: "x", count: 220)
        let kept = AgentMessages.foldedText(barelyLong)
        XCTAssertFalse(kept.folded)
        XCTAssertEqual(kept.text, barelyLong)

        let overLimit = String(repeating: "x", count: 221)
        let cutHard = AgentMessages.foldedText(overLimit)
        XCTAssertTrue(cutHard.folded)
        XCTAssertEqual(cutHard.text, String(repeating: "x", count: 180) + "…")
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
