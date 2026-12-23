import Foundation

/// Outcome of background post-write prompt submission verification (`agent.get`).
public enum PromptVerificationVerdict: Equatable, Sendable {
    /// Prompt has not yet settled; keep polling until the verification window ends.
    case pending
    /// Submission confirmed (composer cleared cleanly, a newer write attempt took over,
    /// or — on servers without composer attempt tracking — agent transitioned to working).
    case submitted
    /// Verification window elapsed while this attempt's draft is still sitting unsubmitted
    /// in the agent's composer (`agent_prompt_unsubmitted` equivalent).
    case unsubmitted
    /// Verification window elapsed (or agent identity changed) without proof either way.
    case writtenToPty
}

/// Pure classifier mirroring `herdr`'s `observe_prompt_effect` so the app can return
/// immediately once a prompt is written to the terminal PTY and verify submission in
/// the background without blocking the composer or hiding real unsubmitted failures.
public struct PromptSendVerifier: Equatable, Sendable {
    /// 5 spaced probes over 6 s (0.4 s, 1.2 s, 2.5 s, 4.0 s, 6.0 s).
    public static let defaultProbeDelaysNanoseconds: [UInt64] = [
        400_000_000,
        800_000_000,
        1_300_000_000,
        1_500_000_000,
        2_000_000_000,
    ]

    public let prompted: AgentInfo?
    public private(set) var composerObserved: Bool

    public init(prompted: AgentInfo?) {
        self.prompted = prompted
        self.composerObserved = prompted?.composer?.state == "draft_present"
    }

    /// True if the initial `agent.prompt` reply already proves submission cleanly.
    public mutating func alreadySubmitted() -> Bool {
        guard let prompted else { return false }
        return observe(prompted, timedOut: false) == .submitted
    }

    public mutating func observe(_ current: AgentInfo, timedOut: Bool) -> PromptVerificationVerdict {
        if let prompted, !Self.sameAgent(prompted, current) {
            return .writtenToPty
        }
        let attemptID = prompted?.composer?.attemptID
        let currentAttemptID = current.composer?.attemptID
        let sameAttempt = attemptID != nil && currentAttemptID == attemptID
        let composerMatches = sameAttempt && current.composer?.state == "draft_present"
        if composerMatches {
            composerObserved = true
        }
        let submitAbandoned =
            prompted?.composer?.submitAbandoned == true
            || current.composer?.submitAbandoned == true
        if sameAttempt,
           Self.isStableEmpty(current.composer?.evidence),
           !submitAbandoned,
           composerObserved || current.composer?.state == "empty"
        {
            return .submitted
        }
        // A newer prompt attempt took over the composer (e.g. a human keystroke changed
        // input_source): herdr treats a different attempt as no evidence of submission,
        // never as proof of submission.
        if let attemptID, let currentAttemptID, currentAttemptID != attemptID {
            return .writtenToPty
        }
        // Without attempt-bound composer evidence (older herdr or harness without
        // composer detection), an observed transition into working confirms the turn.
        if attemptID == nil,
           current.agentStatus == "working",
           prompted?.agentStatus != "working"
            || (current.stateChangeSeq ?? 0) > (prompted?.stateChangeSeq ?? 0)
        {
            return .submitted
        }
        if !timedOut {
            return .pending
        }
        return composerMatches ? .unsubmitted : .writtenToPty
    }

    private static func sameAgent(_ a: AgentInfo, _ b: AgentInfo) -> Bool {
        if let ta = a.terminalID, let tb = b.terminalID, !ta.isEmpty, !tb.isEmpty, ta != tb {
            return false
        }
        if let aa = a.agent, let ab = b.agent, aa != ab {
            return false
        }
        return true
    }

    private static func isStableEmpty(_ evidence: ComposerEvidence?) -> Bool {
        guard let evidence else { return false }
        return evidence.frameStable == true
            && evidence.region == "empty"
            && evidence.cursor != "conflict"
            && evidence.style != "conflict"
    }
}
