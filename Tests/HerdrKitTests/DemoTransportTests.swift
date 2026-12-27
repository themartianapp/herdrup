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
}
