import Foundation
import XCTest
@testable import HerdrKit

/// What an open chat shows once its question is answered or its agent moves on.
final class AnsweredQuestionTests: XCTestCase {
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
