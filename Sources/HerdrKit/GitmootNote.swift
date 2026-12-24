import Foundation

// MARK: - gitmoot.message.show wire types

/// Full Gitmoot message returned by `gitmoot.message.show` (`type: "gitmoot_message"`).
public struct GitmootMessage: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let threadID: String?
    public let replyTo: String?
    public let from: String
    public let to: String
    public let message: String
    public let createdAt: String
    public let kind: String

    public init(
        id: String,
        threadID: String? = nil,
        replyTo: String? = nil,
        from: String,
        to: String,
        message: String,
        createdAt: String,
        kind: String
    ) {
        self.id = id
        self.threadID = threadID
        self.replyTo = replyTo
        self.from = from
        self.to = to
        self.message = message
        self.createdAt = createdAt
        self.kind = kind
    }

    enum CodingKeys: String, CodingKey {
        case id
        case threadID = "thread_id"
        case replyTo = "reply_to"
        case from, to, message
        case createdAt = "created_at"
        case kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try Self.decodeID(from: c, forKey: .id)
        threadID = try Self.decodeOptionalID(from: c, forKey: .threadID)
        replyTo = try Self.decodeOptionalID(from: c, forKey: .replyTo)
        from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
        to = try c.decodeIfPresent(String.self, forKey: .to) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "message"
    }

    private static func decodeID(
        from c: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> String {
        if let s = try? c.decode(String.self, forKey: key) { return s }
        if let n = try? c.decode(UInt64.self, forKey: key) { return String(n) }
        if let n = try? c.decode(Int64.self, forKey: key) { return String(n) }
        return try c.decode(String.self, forKey: key)
    }

    private static func decodeOptionalID(
        from c: KeyedDecodingContainer<CodingKeys>,
        forKey key: CodingKeys
    ) throws -> String? {
        if (try? c.decodeNil(forKey: key)) == true { return nil }
        if let s = try? c.decodeIfPresent(String.self, forKey: key) {
            return s.isEmpty ? nil : s
        }
        if let n = try? c.decodeIfPresent(UInt64.self, forKey: key) {
            return String(n)
        }
        if let n = try? c.decodeIfPresent(Int64.self, forKey: key) {
            return String(n)
        }
        return nil
    }

    /// Parsed timestamp for `createdAt` (RFC3339 with or without fractional seconds, or SQLite
    /// `"yyyy-MM-dd HH:mm:ss"` UTC).
    public var createdAtDate: Date? {
        Self.parseCreatedAt(createdAt)
    }

    /// Parses a Gitmoot `created_at` string (RFC3339 or SQLite UTC datetime) into a `Date`.
    public static func parseCreatedAt(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }

        let internet = ISO8601DateFormatter()
        internet.formatOptions = [.withInternetDateTime]
        if let date = internet.date(from: trimmed) { return date }

        let sqlite = DateFormatter()
        sqlite.locale = Locale(identifier: "en_US_POSIX")
        sqlite.timeZone = TimeZone(secondsFromGMT: 0)
        sqlite.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return sqlite.date(from: trimmed)
    }
}

/// Errors returned by `HerdrClient.gitmootMessageShow(id:)`.
public enum GitmootMessageError: Error, Equatable, Sendable {
    /// Server does not advertise `gitmoot_message_show` or rejects the method as unknown.
    case unsupported
    /// `invalid_params` (e.g. non-numeric message ID).
    case invalidParams(String)
    /// `gitmoot_missing` (gitmoot CLI is not installed on the server).
    case gitmootMissing(String)
    /// `gitmoot_message_not_found` (message ID does not exist or is inaccessible).
    case notFound(String)
    /// `gitmoot_failed` (gitmoot exited with an error).
    case failed(String)
    /// Any other server or transport error.
    case other(String)

    public static func from(_ error: APIError) -> GitmootMessageError {
        if error.isUnknownMethod { return .unsupported }
        switch error.code {
        case "invalid_params": return .invalidParams(error.message)
        case "gitmoot_missing": return .gitmootMissing(error.message)
        case "gitmoot_message_not_found": return .notFound(error.message)
        case "gitmoot_failed": return .failed(error.message)
        default: return .other(error.message)
        }
    }

    /// Plain-language explanation shown in the note sheet when the full message cannot be loaded.
    public var plainReason: String {
        switch self {
        case .unsupported:
            return "This server does not support loading full Gitmoot messages."
        case .invalidParams:
            return "Invalid Gitmoot message ID."
        case .gitmootMissing:
            return "Gitmoot is not available on this server."
        case .notFound:
            return "Message was not found in Gitmoot."
        case .failed(let message):
            return message.isEmpty ? "Gitmoot returned an error." : message
        case .other(let message):
            return message.isEmpty ? "Could not reach the server." : message
        }
    }
}

// MARK: - Pure Gitmoot note parser

/// One message parsed from a Gitmoot transcript note's body (no network call).
public struct GitmootNoteMessage: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: String?
    public let thread: String?
    public let from: String?
    public let excerpt: String

    public init(
        id: String,
        kind: String? = nil,
        thread: String? = nil,
        from: String? = nil,
        excerpt: String
    ) {
        self.id = id
        self.kind = kind
        self.thread = thread
        self.from = from
        self.excerpt = excerpt
    }
}

/// Structured summary parsed from a `TranscriptNote` with `source == .gitmoot`.
public struct ParsedGitmootNote: Sendable, Equatable {
    /// Recipient role from `"org-reply:<role>"` or `"awaited fact for <role>"`, if present.
    public let to: String?
    /// Per-message summaries parsed from the note body.
    public let messages: [GitmootNoteMessage]
    /// Ordered, deduplicated message IDs referenced by the note (from `note.messageIDs`
    /// when present, combined with parsed/footer IDs).
    public let messageIDs: [String]
    /// Ordered, deduplicated senders for the card header; falls back to `note.from`.
    public let senders: [String]
    /// Primary message kind (e.g. `"message"`), if parsed.
    public let kind: String?
    /// One-line excerpt for the compact 8B card.
    public let cardExcerpt: String

    /// Number of referenced messages (drives the count badge when > 1 and sheet title).
    /// Always matches `resolvedMessages.count` (#1469).
    public var messageCount: Int {
        messageIDs.isEmpty ? messages.count : messageIDs.count
    }

    /// Bold sender label for the 8B card's first row, falling back to title / `"Gitmoot"`.
    public func senderLabel(fallbackTitle: String) -> String {
        if !senders.isEmpty { return senders.joined(separator: ", ") }
        let trimmed = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Gitmoot" : trimmed
    }

    /// Chronological slots for the 8B sheet: one entry per referenced message ID,
    /// using the parsed summary when available.
    public var resolvedMessages: [GitmootNoteMessage] {
        if messageIDs.isEmpty { return messages }
        var byID: [String: GitmootNoteMessage] = [:]
        for msg in messages { byID[msg.id] = msg }
        return messageIDs.map { id in
            byID[id] ?? GitmootNoteMessage(id: id, kind: kind, thread: nil, from: nil, excerpt: "")
        }
    }
}

/// Pure, zero-network parser for Gitmoot wake/reply transcript notes.
public enum GitmootNoteParser {
    // Matches: `org-reply:<role>`
    private static let orgReplyRegex = try! NSRegularExpression(
        pattern: #"\borg-reply:([A-Za-z0-9._-]+)"#,
        options: []
    )
    // Matches: `awaited fact for <role>`
    private static let awaitedFactRegex = try! NSRegularExpression(
        pattern: #"\bawaited fact for ([A-Za-z0-9._-]+)"#,
        options: [.caseInsensitive]
    )
    // Matches: `message 702409 [message] thread 701636 from fleetup; gitmoot message show 702409:`
    // (`thread <id>` and `gitmoot message show <id>:` are optional for resilience).
    private static let messageHeaderRegex = try! NSRegularExpression(
        pattern: #"\bmessage\s+(\d+)\s+\[([^\]]+)\](?:\s+thread\s+(\d+))?\s+from\s+([^\s;:]+)\s*;\s*(?:gitmoot\s+message\s+show\s+\d+\s*:\s*)?"#,
        options: []
    )
    // Matches trailing footer `\n\nMessage ID(s): ...`
    private static let footerRegex = try! NSRegularExpression(
        pattern: #"(?:\r?\n){2,}Message IDs?:\s*([0-9,\s]+)"#,
        options: []
    )
    // Matches summary header `3 messages: 702409, 702411, 702424.`
    private static let headerIDsRegex = try! NSRegularExpression(
        pattern: #"\b\d+\s+messages?:\s*([0-9,\s]+)"#,
        options: [.caseInsensitive]
    )
    private static let digitsRegex = try! NSRegularExpression(
        pattern: #"\d+"#,
        options: []
    )

    public static func parse(_ note: TranscriptNote) -> ParsedGitmootNote {
        let body = note.body
        let to = extractRecipient(from: body) ?? extractRecipient(from: note.title)

        // Separate the body content from any trailing `Message ID(s): ...` footer.
        let footerNSRange = footerRegex.firstMatch(
            in: body,
            range: NSRange(body.startIndex..., in: body)
        )
        let contentEnd: String.Index
        var footerIDs: [String] = []
        if let match = footerNSRange, let fullRange = Range(match.range, in: body) {
            contentEnd = fullRange.lowerBound
            if let idsRange = Range(match.range(at: 1), in: body) {
                footerIDs = extractDigits(in: String(body[idsRange]))
            }
        } else {
            contentEnd = body.endIndex
        }
        let content = String(body[..<contentEnd])

        // Collect authoritative wire message IDs first (herdr #943) when present.
        var orderedIDs: [String] = []
        var seenIDs: Set<String> = []
        func appendIDs(_ ids: [String]) {
            for raw in ids {
                let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, id.allSatisfy(\.isNumber), seenIDs.insert(id).inserted else { continue }
                orderedIDs.append(id)
            }
        }
        appendIDs(note.messageIDs)
        let authoritativeWireIDs = seenIDs

        // Parse per-message blocks. When wire `message_ids` is present, ignore quoted
        // message headers for unrelated IDs inside excerpts (#1469).
        let contentNSRange = NSRange(content.startIndex..., in: content)
        let rawMatches = messageHeaderRegex.matches(in: content, range: contentNSRange)
        let matches: [NSTextCheckingResult]
        if authoritativeWireIDs.isEmpty {
            matches = rawMatches
        } else {
            matches = rawMatches.filter { match in
                guard let idRange = Range(match.range(at: 1), in: content) else { return false }
                return authoritativeWireIDs.contains(String(content[idRange]))
            }
        }
        var parsedMessages: [GitmootNoteMessage] = []
        parsedMessages.reserveCapacity(matches.count)

        for (index, match) in matches.enumerated() {
            guard let fullRange = Range(match.range, in: content),
                  let idRange = Range(match.range(at: 1), in: content),
                  let kindRange = Range(match.range(at: 2), in: content),
                  let fromRange = Range(match.range(at: 4), in: content)
            else { continue }

            let id = String(content[idRange])
            let kind = String(content[kindRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let thread: String? = Range(match.range(at: 3), in: content).map { String(content[$0]) }
            let from = String(content[fromRange]).trimmingCharacters(in: .whitespacesAndNewlines)

            let excerptStart = fullRange.upperBound
            let excerptEnd: String.Index
            if index + 1 < matches.count,
               let nextRange = Range(matches[index + 1].range, in: content) {
                excerptEnd = nextRange.lowerBound
            } else {
                excerptEnd = content.endIndex
            }
            let rawExcerpt = String(content[excerptStart..<excerptEnd])
                .trimmingCharacters(in: .whitespacesAndNewlines)

            parsedMessages.append(GitmootNoteMessage(
                id: id,
                kind: kind.isEmpty ? nil : kind,
                thread: thread,
                from: from.isEmpty ? nil : from,
                excerpt: rawExcerpt
            ))
        }

        // Fall back to inline message headers, the summary prefix before the first message
        // header, and the footer when the server did not supply wire `message_ids`.
        if orderedIDs.isEmpty {
            appendIDs(parsedMessages.map(\.id))
            let headerEnd = matches.first.flatMap { Range($0.range, in: content)?.lowerBound } ?? content.endIndex
            let headerPrefix = String(content[..<headerEnd])
            let headerRange = NSRange(headerPrefix.startIndex..., in: headerPrefix)
            if let headerMatch = headerIDsRegex.firstMatch(in: headerPrefix, range: headerRange),
               let idsRange = Range(headerMatch.range(at: 1), in: headerPrefix) {
                appendIDs(extractDigits(in: String(headerPrefix[idsRange])))
            }
            appendIDs(footerIDs)
        }

        // Unique senders in order.
        var senders: [String] = []
        var seenSenders: Set<String> = []
        for msg in parsedMessages {
            if let sender = msg.from, !sender.isEmpty, seenSenders.insert(sender).inserted {
                senders.append(sender)
            }
        }
        if senders.isEmpty, let fallbackFrom = note.from?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fallbackFrom.isEmpty {
            senders = [fallbackFrom]
        }

        let primaryKind = parsedMessages.compactMap(\.kind).first

        // Card excerpt: latest parsed message's excerpt (cleaned of redundant sender prefix),
        // falling back to note body's first non-empty line or note title.
        let cardExcerpt: String
        if let last = parsedMessages.last(where: { !$0.excerpt.isEmpty }) {
            cardExcerpt = cleanExcerpt(last.excerpt, sender: last.from)
        } else {
            let firstLine = body
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            cardExcerpt = firstLine ?? note.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return ParsedGitmootNote(
            to: to,
            messages: parsedMessages,
            messageIDs: orderedIDs,
            senders: senders,
            kind: primaryKind,
            cardExcerpt: cardExcerpt
        )
    }

    private static func extractRecipient(from text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        if let match = orgReplyRegex.firstMatch(in: text, range: range),
           let r = Range(match.range(at: 1), in: text) {
            return String(text[r])
        }
        if let match = awaitedFactRegex.firstMatch(in: text, range: range),
           let r = Range(match.range(at: 1), in: text) {
            return String(text[r])
        }
        return nil
    }

    private static func extractDigits(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return digitsRegex.matches(in: text, range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    /// Strips a leading `<sender>: ` prefix (case-insensitive) when the excerpt repeats the
    /// sender already shown on row 1, and collapses newlines into single spaces.
    private static func cleanExcerpt(_ raw: String, sender: String?) -> String {
        var text = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let sender, !sender.isEmpty {
            let prefix = "\(sender):"
            if text.lowercased().hasPrefix(prefix.lowercased()) {
                let remainder = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !remainder.isEmpty { text = remainder }
            }
        }
        return text
    }
}
