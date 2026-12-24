import Foundation

/// Outcome of background post-write prompt submission verification (`agent.get`).
public enum PromptVerificationVerdict: Equatable, Sendable {
    /// Prompt has not yet settled; keep polling until the verification window ends.
    case pending
    /// Submission confirmed (composer cleared cleanly, or — on servers without composer attempt
    /// tracking — agent transitioned to working relative to a non-nil echoed snapshot).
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
        // composer detection), an observed transition into working relative to a
        // non-nil echoed snapshot confirms the turn (#1454).
        if let prompted,
           attemptID == nil,
           current.agentStatus == "working",
           prompted.agentStatus != "working"
            || (current.stateChangeSeq ?? 0) > (prompted.stateChangeSeq ?? 0)
        {
            return .submitted
        }
        if !timedOut {
            return .pending
        }
        return composerMatches ? .unsubmitted : .writtenToPty
    }

    public static func sameAgent(_ a: AgentInfo, _ b: AgentInfo) -> Bool {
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

    /// Runs the spaced `agent.get` verification loop with injected `sleep`, `isMatched`, and
    /// `fetchAgent` hooks so both iOS (`HerdrApp`) and Linux Swift tests drive the exact same
    /// probe scheduling, fetch-failure, cancellation, and match-suppression behavior (#1456).
    public static func run(
        prompted: AgentInfo?,
        delays: [UInt64] = defaultProbeDelaysNanoseconds,
        sleep: @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        isMatched: @Sendable () async -> Bool,
        fetchAgent: @Sendable () async -> AgentInfo?
    ) async -> PromptSendVerificationOutcome {
        var verifier = PromptSendVerifier(prompted: prompted)
        for (index, delay) in delays.enumerated() {
            await sleep(delay)
            guard !Task.isCancelled else { return .cancelled }
            if await isMatched() {
                return .alreadyMatched
            }
            let isLast = index == delays.count - 1
            guard let live = await fetchAgent() else {
                if isLast {
                    return await isMatched() ? .alreadyMatched : .writtenToPty
                }
                continue
            }
            guard !Task.isCancelled else { return .cancelled }
            switch verifier.observe(live, timedOut: isLast) {
            case .pending:
                continue
            case .submitted:
                return .submitted
            case .unsubmitted:
                return await isMatched() ? .alreadyMatched : .unsubmitted
            case .writtenToPty:
                return await isMatched() ? .alreadyMatched : .writtenToPty
            }
        }
        return .writtenToPty
    }
}

/// Pure gate deciding whether a background prompt-verification outcome may surface a
/// footer notice (#1467). Unrelated note changes (attaching a file, a successful key cap)
/// must NOT drop an unsubmitted-prompt warning; only something that supersedes the prompt
/// may drop it: a newer send, the pane's agent changing, or the prompt being confirmed.
public struct PromptNoticeGate: Equatable, Sendable {
    public let sendEpoch: Int
    public let promptedAgent: AgentInfo?

    public init(sendEpoch: Int, promptedAgent: AgentInfo?) {
        self.sendEpoch = sendEpoch
        self.promptedAgent = promptedAgent
    }

    public func shouldSurface(
        outcome: PromptSendVerificationOutcome,
        currentSendEpoch: Int,
        currentAgent: AgentInfo?,
        isConfirmed: Bool = false
    ) -> Bool {
        guard sendEpoch == currentSendEpoch, !isConfirmed else { return false }
        if let prompted = promptedAgent, let current = currentAgent,
           !PromptSendVerifier.sameAgent(prompted, current) {
            return false
        }
        switch outcome {
        case .unsubmitted, .writtenToPty:
            return true
        case .cancelled, .alreadyMatched, .submitted:
            return false
        }
    }
}

/// Final outcome of running the background post-write prompt verification loop (#1456).
public enum PromptSendVerificationOutcome: Equatable, Sendable {
    /// Task was cancelled (e.g. view disappeared or superseded by a newer send).
    case cancelled
    /// Prompt already appeared in the live transcript (no failure notice should show).
    case alreadyMatched
    /// Prompt submission was confirmed by `agent.get`.
    case submitted
    /// Prompt draft remained unsubmitted in the agent's composer at timeout.
    case unsubmitted
    /// Verification timed out, fetch failed on the final probe, or another attempt took over.
    case writtenToPty
}
