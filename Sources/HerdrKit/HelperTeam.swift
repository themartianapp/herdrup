import Foundation

/// One message a helper wrote to the agent.
public struct HelperMessage: Sendable, Equatable, Identifiable {
    /// The transcript entry it came in.
    public let id: String
    public let tsMs: UInt64
    public let text: String

    public init(id: String, tsMs: UInt64, text: String) {
        self.id = id
        self.tsMs = tsMs
        self.text = text
    }
}

/// A helper with what it wrote, oldest first; never empty.
public struct HelperTeamMember: Sendable, Equatable, Identifiable {
    public let name: String
    public internal(set) var messages: [HelperMessage]

    public init(name: String, messages: [HelperMessage]) {
        self.name = name
        self.messages = messages
    }

    public var id: String { name }

    private static func openKey(_ message: String) -> String { "helper:\(message)" }

    public func isOpen(in expanded: Set<String>) -> Bool {
        !expanded.isEmpty && messages.contains { expanded.contains(Self.openKey($0.id)) }
    }

    /// By every message: an older page can bring earlier ones, a reload can drop the first.
    public func setOpen(_ open: Bool, in expanded: inout Set<String>) {
        for message in messages {
            if open { expanded.insert(Self.openKey(message.id)) } else { expanded.remove(Self.openKey(message.id)) }
        }
    }

    func openKeys(in expanded: Set<String>) -> [String] {
        messages.map { Self.openKey($0.id) }.filter(expanded.contains)
    }
}

/// What the agent's helpers wrote to it, as one card in the chat (owner 2026-12-30): each helper
/// with the last it said and whether it still works; a press shows all it wrote.
public struct HelperTeamRow: Sendable, Equatable, Identifiable {
    /// The entry of its first message.
    public let id: String
    /// In the order of their first message.
    public internal(set) var helpers: [HelperTeamMember]

    public init(id: String, helpers: [HelperTeamMember]) {
        self.id = id
        self.helpers = helpers
    }

    mutating func add(_ message: HelperMessage, from name: String) {
        if let index = helpers.firstIndex(where: { $0.name == name }) {
            helpers[index].messages.append(message)
        } else {
            helpers.append(HelperTeamMember(name: name, messages: [message]))
        }
    }

    /// Every entry the card holds.
    public var joinedIDs: [String] { helpers.flatMap { $0.messages.map(\.id) } }

    /// The keys in `expanded` that hold its helpers open.
    public func openKeys(in expanded: Set<String>) -> [String] {
        expanded.isEmpty ? [] : helpers.flatMap { $0.openKeys(in: expanded) }
    }

    /// What search reads of the card.
    public var searchText: String {
        helpers.map { ([$0.name] + $0.messages.map(\.text)).joined(separator: "\n") }.joined(separator: "\n")
    }

    /// Opens the helpers whose messages say `query` in their `plain` text, the one search reads: a
    /// match can cross markup.
    public func openMatches(query: String, in expanded: inout Set<String>, plain: (String) -> String) {
        guard !query.isEmpty else { return }
        for helper in helpers where helper.messages.contains(where: {
            !TranscriptSearch.matches(in: plain($0.text), query: query, limit: 1).isEmpty
        }) {
            helper.setOpen(true, in: &expanded)
        }
    }

    /// How each helper is doing, by name, as far as `subagents` tells.
    public func states(_ subagents: [TranscriptSubagent]) -> [String: TranscriptSubagentStatus] {
        guard !subagents.isEmpty else { return [:] }
        var states: [String: TranscriptSubagentStatus] = [:]
        for helper in helpers {
            // omp names a helper's helper "Parent.Child".
            let own = subagents.last { $0.id == helper.name }
            states[helper.name] = (own ?? subagents.last { $0.id.hasSuffix(".\(helper.name)") })?.status
        }
        return states
    }
}

public enum HelperTeam {
    /// omp's first line of a message from another agent of the same session.
    private static let headRegex = try! NSRegularExpression(
        pattern: #"^Incoming IRC message from agent `([^`]+)`(?: \(reply to [^)]*\))?:?$"#)
    /// What omp tells the agent under the message: how to answer, and that its wait ended early.
    private static let trailerRegex = try! NSRegularExpression(
        pattern: #"\n+(?:Sent while [^\n]*\n+)?If response expected, reply [\s\S]*$"#)

    /// Who wrote `note` and what, when it is a helper's message.
    public static func message(_ note: TranscriptNote) -> (from: String, text: String)? {
        guard note.source == .other, note.title.hasPrefix("Incoming IRC message"),
              let match = headRegex.firstMatch(
                in: note.title, range: NSRange(note.title.startIndex..., in: note.title)),
              let name = Range(match.range(at: 1), in: note.title)
        else { return nil }
        let body = "\n" + note.body
        let text = trailerRegex.stringByReplacingMatches(
            in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "")
        return (String(note.title[name]), text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// What a notice only the agent needed says in a line: omp's own words, without the end that
    /// leads to the text under them.
    public static func noticeWords(_ note: TranscriptNote) -> String {
        let services = AgentMessages.serviceEnds(note: note)
        if services.count > 1 {
            let failed = services.filter { AgentMessages.serviceEnd(title: $0.title)?.end == "failed" }.count
            return "\(services.count) supervised processes ended" + (failed > 0 ? ", \(failed) failed" : "")
        }
        var title = note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.hasPrefix("Late LSP diagnostics") { return "Code check finished" }
        if title.hasSuffix(":") { title.removeLast() }
        if title.isEmpty { title = "Notice" }
        guard let from = note.from, !from.isEmpty else { return title }
        return "\(title) · from \(from)"
    }
}
