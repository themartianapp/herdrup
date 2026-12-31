import Foundation

/// Normalizes who sent a `user` transcript entry at decode time so every later consumer
/// (bubbles, search, copy, prompt history, jump-to-previous-mine) sees the guest author and
/// the text without an older server's `<label> (via MCP): ` prefix.
public enum GuestPromptAttribution {
    public static let mcpMarker = " (via MCP): "
    public static let maxLabelLength = 64

    public struct Normalized: Sendable, Equatable {
        public let author: TranscriptAuthor
        public let text: String

        public init(author: TranscriptAuthor, text: String) {
            self.author = author
            self.text = text
        }
    }

    public static func normalize(
        rawAuthor: String?,
        authorName: String?,
        authorVia: String?,
        text: String
    ) -> Normalized {
        if rawAuthor == "guest" {
            let via: TranscriptAuthorVia = (authorVia == "mcp") ? .mcp : .herdrup
            return Normalized(author: .guest(name: authorName, via: via), text: text)
        }
        if let legacy = parseLegacyMCPLabel(text) {
            return legacy
        }
        return Normalized(author: .owner, text: text)
    }

    /// Parses an older server's `<label> (via MCP): <text>` prefix when `entry.author` is
    /// `"owner"` (or absent). Matches only when the text starts with 1 to 64 characters without
    /// a line break followed by `" (via MCP): "`; the first marker wins and any marker after a
    /// line break stays ordinary text.
    public static func parseLegacyMCPLabel(_ text: String) -> Normalized? {
        guard let markerRange = text.range(of: mcpMarker) else { return nil }
        let prefix = text[..<markerRange.lowerBound]
        guard !prefix.contains(where: \.isNewline) else { return nil }
        guard prefix.count >= 1, prefix.count <= maxLabelLength else { return nil }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let body = String(text[markerRange.upperBound...])
        return Normalized(author: .guest(name: trimmed, via: .mcp), text: body)
    }
}

/// Who is reading a chat, used to decide which prompts sit on the right vs. the left.
public enum GuestPromptReader: Sendable, Equatable {
    case owner
    case guest(name: String, ownerName: String)
}

/// Header and avatar data for a prompt drawn on the left (someone other than the reader).
public struct GuestPromptHeader: Sendable, Equatable {
    public let name: String
    /// `"via HerdrUp"`, `"via <App>"`, `"via AI app"`, or `nil` (for the owner in a guest's view).
    public let how: String?
    /// Uppercase first character of `name` for the 30 pt neutral avatar circle.
    public let initial: String

    public init(name: String, how: String?, initial: String) {
        self.name = name
        self.how = how
        self.initial = initial
    }

    /// VoiceOver prefix read before the message text, e.g. `"Joe, via Orca, 12:16"`.
    public func accessibilityPrefix(time: String?) -> String {
        var parts = [name]
        if let how, !how.isEmpty { parts.append(how) }
        if let time, !time.isEmpty { parts.append(time) }
        return parts.joined(separator: ", ")
    }
}

/// Pure wording and lookup rules for guest/other-sender prompt bubbles (design option 1).
public enum GuestPromptPresentation {
    /// Maps each exact connection label to its client name when the list gives **exactly one**
    /// distinct non-empty client name for that label. Unknown (0) or ambiguous (2+) labels are
    /// omitted so callers fall back to `"via AI app"`.
    /// Ended connections count too: what they wrote stays in the chat.
    public static func clientNamesByLabel(from connections: [McpConnection]) -> [String: String] {
        clientNamesByLabel(from: connections.map { (label: $0.label, clientName: $0.clientName) })
    }

    public static func clientNamesByLabel(from pairs: [(label: String, clientName: String)]) -> [String: String] {
        var byLabel: [String: Set<String>] = [:]
        for pair in pairs {
            guard !pair.label.isEmpty else { continue }
            let client = pair.clientName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !client.isEmpty else { continue }
            byLabel[pair.label, default: []].insert(client)
        }
        var unique: [String: String] = [:]
        unique.reserveCapacity(byLabel.count)
        for (label, clients) in byLabel where clients.count == 1 {
            if let only = clients.first {
                unique[label] = only
            }
        }
        return unique
    }

    /// Returns the left-side header when `author` is someone other than `reader`, or `nil`
    /// when the prompt belongs on the right as the reader's own bubble.
    public static func header(
        for author: TranscriptAuthor?,
        reader: GuestPromptReader,
        mcpClientNames: [String: String] = [:]
    ) -> GuestPromptHeader? {
        switch (reader, author) {
        case (.owner, .guest(let rawName, let via)?):
            let trimmed = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = trimmed.isEmpty ? "Guest" : trimmed
            let how: String
            switch via {
            case .herdrup:
                how = "via HerdrUp"
            case .mcp:
                if !trimmed.isEmpty, let app = mcpClientNames[trimmed], !app.isEmpty {
                    how = "via \(app)"
                } else {
                    how = "via AI app"
                }
            }
            return GuestPromptHeader(name: displayName, how: how, initial: initial(for: displayName))

        case (.guest(_, let ownerName), .owner?):
            let trimmed = ownerName.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmed.isEmpty ? "Owner" : trimmed
            return GuestPromptHeader(name: displayName, how: nil, initial: initial(for: displayName))

        case (.guest(let me, _), .guest(let rawName, let via)?):
            // An AI app's connection may carry the reader's name; its messages are not theirs.
            if via != .mcp, rawName == me { return nil }
            let trimmed = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName = trimmed.isEmpty ? "Guest" : trimmed
            let how = (via == .mcp) ? "via AI app" : "via HerdrUp"
            return GuestPromptHeader(name: displayName, how: how, initial: initial(for: displayName))

        default:
            return nil
        }
    }

    public static func initial(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }
}
