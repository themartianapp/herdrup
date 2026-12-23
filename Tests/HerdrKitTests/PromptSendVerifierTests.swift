import Foundation
import XCTest
@testable import HerdrKit

final class PromptSendVerifierTests: XCTestCase {
    private func agent(
        status: String = "idle",
        seq: UInt64 = 1,
        terminalID: String = "t-1",
        harness: String = "omp",
        composer: ComposerState? = nil
    ) throws -> AgentInfo {
        var obj: [String: Any] = [
            "pane_id": "w1:p1",
            "terminal_id": terminalID,
            "agent": harness,
            "agent_status": status,
            "state_change_seq": seq,
        ]
        if let composer {
            var c: [String: Any] = [:]
            if let s = composer.state { c["state"] = s }
            if let a = composer.attemptID { c["attempt_id"] = a }
            if let ab = composer.submitAbandoned { c["submit_abandoned"] = ab }
            if let ev = composer.evidence {
                var e: [String: Any] = [:]
                if let r = ev.region { e["region"] = r }
                if let fs = ev.frameStable { e["frame_stable"] = fs }
                if let cu = ev.cursor { e["cursor"] = cu }
                if let st = ev.style { e["style"] = st }
                c["evidence"] = e
            }
            obj["composer"] = c
        }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(AgentInfo.self, from: data)
    }

    func testVerifiesComposerClearAfterDraftObserved() throws {
        let initial = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-1"))
        var verifier = PromptSendVerifier(prompted: initial)
        XCTAssertFalse(verifier.alreadySubmitted())

        // Still draft_present before timeout: keep polling, even if agent is already working on a prior turn.
        let stillDraftWhileWorking = try agent(
            status: "working",
            seq: 2,
            composer: ComposerState(state: "draft_present", attemptID: "att-1")
        )
        XCTAssertEqual(verifier.observe(stillDraftWhileWorking, timedOut: false), .pending)

        // Once composer reaches stable empty for the same attempt, confirm submitted.
        let cleared = try agent(
            composer: ComposerState(
                state: "empty",
                attemptID: "att-1",
                evidence: ComposerEvidence(region: "empty", cursor: "unavailable", style: "unavailable", frameStable: true)
            )
        )
        XCTAssertEqual(verifier.observe(cleared, timedOut: false), .submitted)
    }

    func testTimeoutWithDraftStillInComposerSurfacesUnsubmittedFailure() throws {
        let initial = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-2"))
        var verifier = PromptSendVerifier(prompted: initial)
        let stuck = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-2"))
        XCTAssertEqual(verifier.observe(stuck, timedOut: false), .pending)
        XCTAssertEqual(verifier.observe(stuck, timedOut: true), .unsubmitted)
    }

    func testTimeoutWithoutComposerDraftFallsBackToWrittenToPty() throws {
        let initial = try agent(composer: ComposerState(state: "unknown", attemptID: "att-3"))
        var verifier = PromptSendVerifier(prompted: initial)
        let unknown = try agent(composer: ComposerState(state: "unknown", attemptID: "att-3"))
        XCTAssertEqual(verifier.observe(unknown, timedOut: true), .writtenToPty)
    }

    func testNewerAttemptTakeoverReturnsUnverifiedNotSubmitted() throws {
        let initial = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-old"))
        var verifier = PromptSendVerifier(prompted: initial)
        let newer = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-new"))
        XCTAssertEqual(verifier.observe(newer, timedOut: false), .writtenToPty)
        XCTAssertEqual(verifier.observe(newer, timedOut: true), .writtenToPty)
    }

    func testOlderServerWithoutAttemptIDConfirmsOnWorkingTransition() throws {
        let initial = try agent(status: "idle", seq: 5, composer: nil)
        var verifier = PromptSendVerifier(prompted: initial)
        let working = try agent(status: "working", seq: 6, composer: nil)
        XCTAssertEqual(verifier.observe(working, timedOut: false), .submitted)
    }
}
