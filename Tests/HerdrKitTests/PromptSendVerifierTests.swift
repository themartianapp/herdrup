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

    func testNilEchoedSnapshotDoesNotMisreportBusyAgentAsSubmitted() throws {
        // #1454: when an older server returns no echoed AgentInfo snapshot (`prompted == nil`),
        // an already-working agent must NOT be treated as an observed transition to `.submitted`.
        var verifier = PromptSendVerifier(prompted: nil)
        let busy = try agent(status: "working", seq: 9, composer: nil)
        XCTAssertEqual(verifier.observe(busy, timedOut: false), .pending)
        XCTAssertEqual(verifier.observe(busy, timedOut: true), .writtenToPty)
    }

    func testShouldSurfaceNoticeDropsStaleWarningsWhenNoteEpochMoved() {
        // #1453: a quick second send or refusal advances `actionNoteEpoch`, suppressing stale
        // warnings from an earlier send's background verification.
        XCTAssertTrue(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .writtenToPty, capturedNoteEpoch: 3, currentNoteEpoch: 3))
        XCTAssertTrue(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .unsubmitted, capturedNoteEpoch: 3, currentNoteEpoch: 3))
        XCTAssertFalse(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .writtenToPty, capturedNoteEpoch: 3, currentNoteEpoch: 4))
        XCTAssertFalse(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .unsubmitted, capturedNoteEpoch: 3, currentNoteEpoch: 4))
        XCTAssertFalse(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .submitted, capturedNoteEpoch: 3, currentNoteEpoch: 3))
        XCTAssertFalse(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .alreadyMatched, capturedNoteEpoch: 3, currentNoteEpoch: 3))
        XCTAssertFalse(PromptSendVerifier.shouldSurfaceNotice(
            outcome: .cancelled, capturedNoteEpoch: 3, currentNoteEpoch: 3))
    }

    func testBackgroundRunSchedulesProbesAndToleratesTransientFetchFailure() async throws {
        // #1456: drive the real background probe loop with injected sleep and agent.get responses.
        let initial = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-10"))
        let stillDraft = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-10"))
        let cleared = try agent(composer: ComposerState(
            state: "empty",
            attemptID: "att-10",
            evidence: ComposerEvidence(region: "empty", cursor: "unavailable", style: "unavailable", frameStable: true)
        ))
        actor ProbeState {
            var sleeps: [UInt64] = []
            var responses: [AgentInfo?]
            init(_ responses: [AgentInfo?]) { self.responses = responses }
            func recordSleep(_ d: UInt64) { sleeps.append(d) }
            func nextResponse() -> AgentInfo? { responses.isEmpty ? nil : responses.removeFirst() }
        }
        let state = ProbeState([nil, stillDraft, cleared])
        let outcome = await PromptSendVerifier.run(
            prompted: initial,
            delays: [10, 20, 30, 40],
            sleep: { await state.recordSleep($0) },
            isMatched: { false },
            fetchAgent: { await state.nextResponse() }
        )
        XCTAssertEqual(outcome, .submitted)
        let recordedSleeps = await state.sleeps
        XCTAssertEqual(recordedSleeps, [10, 20, 30])
    }

    func testBackgroundRunReturnsWrittenToPtyWhenLastFetchFailsAndSuppressesWhenMatched() async throws {
        let initial = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-11"))
        let failedLast = await PromptSendVerifier.run(
            prompted: initial,
            delays: [1, 2],
            sleep: { _ in },
            isMatched: { false },
            fetchAgent: { nil }
        )
        XCTAssertEqual(failedLast, .writtenToPty)

        let matched = await PromptSendVerifier.run(
            prompted: initial,
            delays: [1, 2],
            sleep: { _ in },
            isMatched: { true },
            fetchAgent: { nil }
        )
        XCTAssertEqual(matched, .alreadyMatched)
    }

    func testBackgroundRunStopsCleanlyWhenCancelledByNewerSend() async throws {
        let initial = try agent(composer: ComposerState(state: "draft_present", attemptID: "att-12"))
        actor Counter {
            var fetches = 0
            func inc() { fetches += 1 }
        }
        let counter = Counter()
        let task = Task {
            await PromptSendVerifier.run(
                prompted: initial,
                delays: [5_000_000_000],
                sleep: { ns in try? await Task.sleep(nanoseconds: ns) },
                isMatched: { false },
                fetchAgent: {
                    await counter.inc()
                    return initial
                }
            )
        }
        task.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        let fetchCount = await counter.fetches
        XCTAssertEqual(fetchCount, 0)
    }
}
