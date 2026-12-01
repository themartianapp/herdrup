import Foundation

/// The @-mention list's keyboard highlight (Up, Down, Return), held by the recipient's routing
/// name (`GramRecipient.id`), never a row number: the list is ordered by most recent sender and
/// reorders when a Gram arrives, so a row number could come to name another agent while the
/// draft still shows the first. A highlighted agent that leaves the list is forgotten
/// (`keep(in:)`): nothing is highlighted until the owner chooses again, also if it comes back.
public struct GramMentionHighlight: Equatable, Sendable {
    /// The highlighted recipient's routing name; nil for none.
    public private(set) var id: String?

    public init(id: String? = nil) {
        self.id = id
    }

    /// The draft or its caret changed: the first agent of the list it now shows.
    public mutating func reset(to agents: [GramRecipient]) {
        id = agents.first?.id
    }

    /// The list changed under the highlight: an agent no longer in `agents` is forgotten.
    public mutating func keep(in agents: [GramRecipient]) {
        if index(in: agents) == nil { id = nil }
    }

    /// The highlighted agent's row in `agents`; nil when none is highlighted or it left.
    public func index(in agents: [GramRecipient]) -> Int? {
        guard let id else { return nil }
        return agents.firstIndex { $0.id == id }
    }

    /// Down (`step` 1) or Up (-1), wrapping; from no highlight, Down reaches the first agent
    /// and Up the last.
    public mutating func move(_ step: Int, in agents: [GramRecipient]) {
        guard !agents.isEmpty else {
            id = nil
            return
        }
        let count = agents.count
        let next: Int
        if let current = index(in: agents) {
            next = ((current + step) % count + count) % count
        } else {
            next = step > 0 ? 0 : count - 1
        }
        id = agents[next].id
    }

    /// The agent Return picks: the highlighted one while it is still listed.
    public func pick(in agents: [GramRecipient]) -> GramRecipient? {
        index(in: agents).map { agents[$0] }
    }
}
