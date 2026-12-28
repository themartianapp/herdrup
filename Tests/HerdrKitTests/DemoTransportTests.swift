import Foundation
import XCTest
@testable import HerdrKit

/// Verifies `DemoTransport` end-to-end through `HerdrClient`: offline invented agents,
/// transcript reading, answering and dismissing the pending question, sending a prompt
/// and getting an invented reply, local PTY echo, and event-stream updates.
final class DemoTransportTests: XCTestCase {

    func testPingAndInitialAgentList() async throws {
        let transport = DemoTransport()
        let client = HerdrClient(transport: transport)

        let info = try await client.serverVersionAndCapabilities()
        XCTAssertEqual(info.version, "demo")
        let caps = try XCTUnwrap(info.capabilities)
        XCTAssertTrue(caps.agentTranscript)
        XCTAssertTrue(caps.agentAnswer)
        XCTAssertTrue(caps.eventsV2)

        let agents = try await client.agentList()
        XCTAssertEqual(agents.count, 4)
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.paneID, $0) })
        XCTAssertEqual(byID[DemoTransport.docsPaneID]?.name, "docs-writer")
        XCTAssertEqual(byID[DemoTransport.docsPaneID]?.agentStatus, "blocked")
        XCTAssertEqual(byID[DemoTransport.docsPaneID]?.inputPending, true)
        XCTAssertEqual(byID[DemoTransport.apiPaneID]?.agentStatus, "working")
        XCTAssertEqual(byID[DemoTransport.mobilePaneID]?.agentStatus, "done")
        XCTAssertEqual(byID[DemoTransport.buildPaneID]?.agentStatus, "idle")
    }

    func testAnswerQuestionTransitionsAgentAndUpdatesTranscriptDelta() async throws {
        let transport = DemoTransport()
        let client = HerdrClient(transport: transport)

        let before = try await client.agentTranscript(target: DemoTransport.docsPaneID)
        XCTAssertEqual(before.pendingAsk?.id, DemoTransport.questionID)
        XCTAssertEqual(before.pendingAsk?.answerable, true)
        XCTAssertEqual(before.pendingAsk?.dismissable, true)

        // Unchanged after-cursor returns an empty delta.
        let unchanged = try await client.agentTranscript(target: DemoTransport.docsPaneID, after: before.after)
        XCTAssertTrue(unchanged.entries.isEmpty)

        let chosen = DemoTransport.questionOptions[0]
        let status = try await client.agentAnswer(
            target: DemoTransport.docsPaneID,
            askID: DemoTransport.questionID,
            option: chosen
        )
        XCTAssertEqual(status, .answered)

        // Fetching with the previous `after` cursor returns the updated ask entry + reply.
        let delta = try await client.agentTranscript(target: DemoTransport.docsPaneID, after: before.after)
        XCTAssertNil(delta.pendingAsk)
        let hasUpdatedAsk = delta.entries.contains { entry in
            if entry.id == DemoTransport.questionID, case .ask(let ask) = entry.kind {
                return ask.answer == [chosen]
            }
            return false
        }
        XCTAssertTrue(hasUpdatedAsk, "after-poll should carry the answered ask entry for in-place merge")
        let hasAnsweredReply = delta.entries.contains { entry in
            if case .reply(let text, _) = entry.kind {
                return text.contains(chosen)
            }
            return false
        }
        XCTAssertTrue(hasAnsweredReply, "answering should append a demo reply naming the chosen option")

        let agents = try await client.agentList()
        let docs = try XCTUnwrap(agents.first { $0.paneID == DemoTransport.docsPaneID })
        XCTAssertEqual(docs.agentStatus, "done")
        XCTAssertEqual(docs.inputPending, false)

        // Second answer must be refused with ask_not_pending.
        do {
            _ = try await client.agentAnswer(
                target: DemoTransport.docsPaneID,
                askID: DemoTransport.questionID,
                option: chosen
            )
            XCTFail("answering an already-answered question should throw")
        } catch let err as APIError {
            XCTAssertEqual(err.code, "ask_not_pending")
        }
    }

    func testDismissQuestionClearsPendingAsk() async throws {
        let transport = DemoTransport()
        let client = HerdrClient(transport: transport)

        let result = try await client.agentDismissAsk(
            target: DemoTransport.docsPaneID,
            askID: DemoTransport.questionID
        )
        XCTAssertTrue(result.dismissed)

        let after = try await client.agentTranscript(target: DemoTransport.docsPaneID)
        XCTAssertNil(after.pendingAsk)

        let agents = try await client.agentList()
        let docs = try XCTUnwrap(agents.first { $0.paneID == DemoTransport.docsPaneID })
        XCTAssertEqual(docs.agentStatus, "done")
    }

    func testPromptAppendsUserTurnAndInventedReply() async throws {
        let transport = DemoTransport()
        let client = HerdrClient(transport: transport)

        let receipt = try await client.promptWithReceipt(
            pane: DemoTransport.mobilePaneID,
            text: "  Hello demo  "
        )
        XCTAssertEqual(receipt.delivery, .submitted)

        let page = try await client.agentTranscript(target: DemoTransport.mobilePaneID)
        let hasUser = page.entries.contains { entry in
            if case .user(let text, _, _) = entry.kind { return text == "Hello demo" }
            return false
        }
        let hasReply = page.entries.contains { entry in
            if case .reply(let text, _) = entry.kind { return text.contains("Offline demo reply") }
            return false
        }
        XCTAssertTrue(hasUser, "prompt should be recorded trimmed")
        XCTAssertTrue(hasReply, "prompt should produce an invented demo reply")
    }

    func testPaneStreamSeedsAndEchoesLocally() async throws {
        let transport = DemoTransport()
        let client = HerdrClient(transport: transport)

        let stream = client.streamTerminal(pane: DemoTransport.docsPaneID)
        var iterator = stream.makeAsyncIterator()

        let first = try await iterator.next()
        guard case .started(let started)? = first else {
            return XCTFail("expected .started frame first, got \(String(describing: first))")
        }
        XCTAssertEqual(started.paneID, DemoTransport.docsPaneID)

        let second = try await iterator.next()
        guard case .frame(let reset)? = second, case .reset = reset else {
            return XCTFail("expected .reset frame second, got \(String(describing: second))")
        }

        try await client.sendText(pane: DemoTransport.docsPaneID, text: "echo hi\r")
        let third = try await iterator.next()
        guard case .frame(let echo)? = third, case .data(_, _, let bytes) = echo else {
            return XCTFail("expected .data echo frame, got \(String(describing: third))")
        }
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "echo hi\r\n$ ")
    }

    func testAnswerNotifiesEventStreamSubscribers() async throws {
        let transport = DemoTransport()
        let stream = transport.stream(#"{"id":"e1","method":"events.subscribe","params":{}}"#)
        var iterator = stream.makeAsyncIterator()

        let ack = try await iterator.next()
        XCTAssertTrue(ack?.contains("subscription_started") == true)

        let client = HerdrClient(transport: transport)
        _ = try await client.agentAnswer(
            target: DemoTransport.docsPaneID,
            askID: DemoTransport.questionID,
            option: DemoTransport.questionOptions[0]
        )

        let update = try await iterator.next()
        XCTAssertTrue(update?.contains("lagged") == true)
    }

    @MainActor
    func testAnsweredQuestionHidesOpenQuestionActionAndTransitionsTrackedPaneToIdle() async throws {
        let transport = DemoTransport()
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: DemoTransport.docsPaneID)
        var tracker = AgentPaneTracker()

        // Initial load: docs-writer needs you and its open question offers "Open question".
        tracker.sync(agents: try await client.agentList())
        let initialDocs = try XCTUnwrap(tracker.agent(for: DemoTransport.docsPaneID))
        XCTAssertEqual(AgentRow(info: initialDocs).group, .needsYou)

        await store.refresh(client: client)
        let openAskItem = try XCTUnwrap(
            store.turns.flatMap(\.items).first { $0.id == DemoTransport.questionID }
        )
        XCTAssertTrue(openAskItem.showsOpenQuestionAction,
                      "an open pending question should offer Open question")

        // Answer the question: local state hides "Open question" at once.
        let chosen = DemoTransport.questionOptions[0]
        let status = try await client.agentAnswer(
            target: DemoTransport.docsPaneID,
            askID: DemoTransport.questionID,
            option: chosen
        )
        XCTAssertEqual(status, .answered)
        store.noteAnswered(askID: DemoTransport.questionID, option: chosen)

        let locallyAnsweredItem = try XCTUnwrap(
            store.turns.flatMap(\.items).first { $0.id == DemoTransport.questionID }
        )
        XCTAssertFalse(locallyAnsweredItem.showsOpenQuestionAction,
                       "answering a question should hide Open question immediately")

        // After refresh + roster sync: "Open question" stays gone and header state is Idle.
        await store.refresh(client: client)
        let refreshedItem = try XCTUnwrap(
            store.turns.flatMap(\.items).first { $0.id == DemoTransport.questionID }
        )
        XCTAssertFalse(refreshedItem.showsOpenQuestionAction,
                       "an answered question must not show Open question after refresh")

        let beforeSync = tracker
        tracker.sync(agents: try await client.agentList())
        let updatedDocs = try XCTUnwrap(tracker.agent(for: DemoTransport.docsPaneID))
        XCTAssertEqual(AgentRow(info: updatedDocs).group, .idle,
                       "tracked pane should transition from Needs you to Idle after answering")
        XCTAssertEqual(tracker.changedPaneIDs(from: beforeSync), [DemoTransport.docsPaneID],
                       "only the answered pane should be marked changed")
    }

    func testOpenQuestionActionHiddenForDismissedHistoricalAndFormAsks() {
        let q = TranscriptQuestion(question: "Pick one?", options: ["A", "B"], multi: false, recommended: 0)
        let pending = TranscriptPendingAsk(id: "q1", questions: [q], answerable: true, dismissable: true)

        let openItem = TranscriptItem.ask(id: "q1", TranscriptAsk(questions: [q]), pending: pending)
        XCTAssertTrue(openItem.showsOpenQuestionAction)

        let answeredItem = TranscriptItem.ask(id: "q1", TranscriptAsk(questions: [q], answer: ["A"]), pending: nil)
        XCTAssertFalse(answeredItem.showsOpenQuestionAction)

        let cancelledItem = TranscriptItem.ask(
            id: "q1", TranscriptAsk(questions: [q], formStatus: .cancelled), pending: nil
        )
        XCTAssertFalse(cancelledItem.showsOpenQuestionAction)

        let historicalItem = TranscriptItem.ask(id: "q1", TranscriptAsk(questions: [q]), pending: nil)
        XCTAssertFalse(historicalItem.showsOpenQuestionAction)

        let formField = AskFormField(name: "title", kind: .text, title: "Title")
        let form = AskForm(fields: [formField])
        let formItem = TranscriptItem.ask(
            id: "q2", TranscriptAsk(questions: [], form: form),
            pending: TranscriptPendingAsk(id: "q2", questions: [], answerable: false, form: form, formAnswerable: true)
        )
        XCTAssertFalse(formItem.showsOpenQuestionAction)
    }

    func testAgentPaneTrackerGuardsTransientComposerLossAndAdoptsRealTransitions() throws {
        func makeAgent(pane: String, name: String, agent: String?, status: String,
                       inputPending: Bool = false) throws -> AgentInfo {
            var obj: [String: Any] = [
                "pane_id": pane,
                "name": name,
                "agent_status": status,
                "input_pending": inputPending,
            ]
            if let agent { obj["agent"] = agent }
            let data = try JSONSerialization.data(withJSONObject: obj)
            return try JSONDecoder().decode(AgentInfo.self, from: data)
        }

        var tracker = AgentPaneTracker()
        let working = try makeAgent(pane: "p1", name: "writer", agent: "omp", status: "working")
        tracker.sync(agents: [working])
        XCTAssertEqual(tracker.agent(for: "p1")?.agentStatus, "working")

        // Transient composer/agent loss without menu input is ignored.
        let blip = try makeAgent(pane: "p1", name: "writer", agent: nil, status: "working")
        tracker.sync(agents: [blip])
        XCTAssertEqual(tracker.agent(for: "p1")?.agent, "omp")

        // Transition to blocked (needsYou) is adopted.
        let blocked = try makeAgent(pane: "p1", name: "writer", agent: "omp", status: "blocked", inputPending: true)
        tracker.sync(agents: [blocked])
        XCTAssertEqual(tracker.agent(for: "p1").map { AgentRow(info: $0).group }, .needsYou)

        // Transition back to done (idle) is adopted.
        let done = try makeAgent(pane: "p1", name: "writer", agent: "omp", status: "done", inputPending: false)
        tracker.sync(agents: [done])
        XCTAssertEqual(tracker.agent(for: "p1").map { AgentRow(info: $0).group }, .idle)

        // Pane absent from a later roster keeps its last known AgentInfo.
        tracker.sync(agents: [])
        XCTAssertEqual(tracker.agent(for: "p1")?.agentStatus, "done")
    }
}
