import Foundation

/// A topic of the to-do; tasks are places in the plan's items.
public struct PlanTopic: Sendable, Equatable {
    /// Empty for tasks without a topic.
    public let name: String
    public internal(set) var left: [Int] = []
    public internal(set) var done: [Int] = []
    /// The agent works on it: it holds the task the status line names (`PlanTopics.next`).
    public internal(set) var current = false

    /// How much of it is done, from 0 to 1.
    public var share: Double { Double(done.count) / Double(max(left.count + done.count, 1)) }
}

/// The to-do by topic (owner 2026-12-30): each topic with how much of it is left, only the one the
/// agent works on open. What is finished stays behind a line.
public enum PlanTopics {
    /// The place of the task the agent works on: the first in progress, else the first one left.
    public static func next(_ items: [TranscriptPlanItem]) -> Int? {
        items.firstIndex { $0.status == .inProgress } ?? items.firstIndex { !$0.done }
    }

    /// The topics in the order of their first task.
    public static func topics(_ items: [TranscriptPlanItem]) -> [PlanTopic] {
        var topics: [PlanTopic] = []
        var places: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            let name = item.phase?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let place = places[name] ?? topics.count
            if place == topics.count {
                places[name] = place
                topics.append(PlanTopic(name: name))
            }
            if item.done { topics[place].done.append(index) } else { topics[place].left.append(index) }
        }
        if let next = next(items), let current = topics.firstIndex(where: { $0.left.contains(next) }) {
            topics[current].current = true
        }
        return topics
    }

    /// Whether the reader sees `key` open: as he left it, else as it `usually` is.
    public static func isOpen(_ key: String, usually: Bool = false, in expanded: Set<String>) -> Bool {
        if expanded.contains("plan-open:\(key)") { return true }
        return usually && !expanded.contains("plan-closed:\(key)")
    }

    public static func setOpen(_ open: Bool, _ key: String, in expanded: inout Set<String>) {
        expanded.remove("plan-\(open ? "closed" : "open"):\(key)")
        expanded.insert("plan-\(open ? "open" : "closed"):\(key)")
    }
}
