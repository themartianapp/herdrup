import Foundation

/// What kept redrawing while the main thread hung, as view and property names.
///
/// Each redraw of a watched view hands over its values. The tally compares them with the ones
/// the same view had at its last redraw and counts the names that differ. The values stay here
/// as hashes and are never part of the summary.
public struct HangTally: Sendable, Equatable {
    /// The longest reason text a crash report carries.
    public static let maxLength = 512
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
