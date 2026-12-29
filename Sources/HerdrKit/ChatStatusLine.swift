import Foundation

// The line above the text box (owner 2026-12-29, design S1): what the agent is doing in one line;
// a tap opens its to-do, reviews, checks and helpers above it. Matches desktop `chatStatus.ts`.

public enum ChatStatusDot: String, Sendable, Equatable {
    case working
    case waiting
    case done
    case idle
}

public struct ChatStatusFacts: Sendable, Equatable {
    public let working: Bool
    /// A question waits for the reader.
    public let asking: Bool
    public let plan: [TranscriptPlanItem]
    public let agents: [TranscriptSubagent]
    public let reviews: [TranscriptReview]
    public let checks: [TranscriptCiCheck]

    public init(
        working: Bool,
        asking: Bool,
        plan: [TranscriptPlanItem] = [],
        agents: [TranscriptSubagent] = [],
        reviews: [TranscriptReview] = [],
        checks: [TranscriptCiCheck] = []
    ) {
        self.working = working
        self.asking = asking
        self.plan = plan
        self.agents = agents
        self.reviews = reviews
        self.checks = checks
    }
}

public struct ChatStatusLine: Sendable, Equatable {
    public let dot: ChatStatusDot
    public let text: String
    public let count: String

    public init(dot: ChatStatusDot, text: String, count: String) {
        self.dot = dot
        self.text = text
        self.count = count
    }

    /// The line's words, nil when there is nothing to open: a waiting question first, then the
    /// current to-do, then what still runs, then "All done" (or the counts of what there is).
    /// A failed check is always named in `count`, since its card is out of sight.
    public static func make(_ facts: ChatStatusFacts) -> ChatStatusLine? {
        let plan = facts.plan
        let agents = facts.agents
        let reviews = facts.reviews
        let checks = facts.checks
        if plan.isEmpty && agents.isEmpty && reviews.isEmpty && checks.isEmpty {
            return nil
        }

        let done = plan.filter(\.done).count
        let next = plan.first(where: { $0.status == .inProgress }) ?? plan.first(where: { !$0.done })
        // Use TranscriptCiCheck's normalised status: failed when status == .failed OR failed > 0
        // (including while other jobs still run), and never for unconfirmed (.unknown) snapshots.
        let failed = checks.filter(\.hasFailure).count
        let count = [
            plan.isEmpty ? nil : "\(done) of \(plan.count)",
            failed > 0 ? "\(counted(failed, "check")) failed" : nil,
        ].compactMap { $0 }.joined(separator: " · ")

        if facts.asking {
            return ChatStatusLine(dot: .waiting, text: "Waiting for your answer", count: count)
        }
        if let next {
            return ChatStatusLine(dot: facts.working ? .working : .idle, text: next.text, count: count)
        }

        let running = parts(
            agents: agents.filter { $0.status == .running }.count,
            reviews: reviews.filter { !$0.isFinished }.count,
            // Unknown/unconfirmed checks are not known to run; in-progress checks are.
            checks: checks.filter(\.isInProgress).count
        )
        if !running.isEmpty {
            return ChatStatusLine(dot: .working, text: "\(listed(running)) running", count: count)
        }
        if !plan.isEmpty {
            return ChatStatusLine(dot: .done, text: "All done", count: count)
        }
        return ChatStatusLine(
            dot: .idle,
            text: listed(parts(agents: agents.count, reviews: reviews.count, checks: checks.count)),
            count: count
        )
    }

    private static func counted(_ n: Int, _ one: String) -> String {
        "\(n) \(one)\(n == 1 ? "" : "s")"
    }

    private static func listed(_ parts: [String]) -> String {
        guard parts.count >= 2 else { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
    }

    private static func parts(agents: Int, reviews: Int, checks: Int) -> [String] {
        [
            agents > 0 ? counted(agents, "helper") : nil,
            reviews > 0 ? counted(reviews, "review") : nil,
            checks > 0 ? counted(checks, "check") : nil,
        ].compactMap { $0 }
    }
}
