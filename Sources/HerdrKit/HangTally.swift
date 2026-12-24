import Foundation

/// What kept redrawing while the main thread hung, as view and property names.
///
/// Each redraw of a watched view hands over its values. The tally compares them with the ones
/// the same view had at its last redraw and counts the names that differ. The values stay here
/// as hashes and are never part of the summary.
public struct HangTally: Sendable, Equatable {
    static let maxLength = CrashReport.maxTerminationLength
    private var counts: [String: Int] = [:]
    private var last: [String: [String: Int]] = [:]

    public init() {}

    /// `id` tells apart views of one type on screen together; it is not reported.
    public mutating func add(view: String, id: String, values: [(name: String, hash: Int)]) {
        let key = view + "/" + id
        let previous = last[key]
        let changed = values.filter { previous?[$0.name] != $0.hash }.map(\.name)
        last[key] = Dictionary(values.map { ($0.name, $0.hash) }, uniquingKeysWith: { _, new in new })
        // The first redraw seen has nothing to compare with.
        let cause = previous == nil ? "first" : changed.isEmpty ? "other" : changed.joined(separator: ",")
        counts["\(view)(\(cause))", default: 0] += 1
    }

    /// "hang 4s, 412 redraws: composer(contentWidth) 300; page(other) 112", the most frequent
    /// first, cut after a whole entry to fit a report.
    public func summary(seconds: Int) -> String {
        let total = counts.values.reduce(0, +)
        var text = "hang \(seconds)s, \(total) redraws"
        let entries = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        for (index, entry) in entries.enumerated() {
            let next = (index == 0 ? ": " : "; ") + "\(entry.key) \(entry.value)"
            guard text.utf8.count + next.utf8.count <= Self.maxLength else { break }
            text += next
        }
        return text
    }
}

/// When a hang is asked about, sampled and reported, counted in ticks of a background timer.
/// Ticks instead of time leave out the time the app was suspended.
public struct HangPhase: Sendable, Equatable {
    public enum Step: Sendable, Equatable {
        case none
        /// Ask the main queue for a sign of life; `answered()` when it comes.
        case ask
        /// The main queue is hung: start to tally redraws.
        case sample
        /// Stop the tally and report it. `ticks`: how long the main queue had been hung.
        case report(ticks: Int)
        /// Stop the tally: the hang ended before the sample said anything.
        case drop
    }

    static let hungTicks = 2
    static let sampleTicks = 2
    static let maxReports = 3

    /// Ticks since the main queue was asked and did not answer; nil while none is asked.
    private var unanswered: Int?
    /// Ticks sampled so far; nil while not sampling.
    private var sampled: Int?
    private var reports = 0

    public init() {}

    public mutating func tick() -> Step {
        guard let waited = unanswered else {
            unanswered = 0
            return .ask
        }
        unanswered = waited + 1
        if let ticks = sampled {
            sampled = ticks + 1
            return ticks + 1 >= Self.sampleTicks ? end() : .none
        }
        guard waited + 1 == Self.hungTicks, reports < Self.maxReports else { return .none }
        sampled = 0
        return .sample
    }

    /// The main queue answered. A sample ends with the hang: later redraws are ordinary ones.
    public mutating func answered() -> Step {
        defer { unanswered = nil }
        guard let ticks = sampled else { return .none }
        if ticks > 0 { return end() }
        sampled = nil
        return .drop
    }

    private mutating func end() -> Step {
        sampled = nil
        reports += 1
        return .report(ticks: unanswered ?? 0)
    }
}
