import Foundation

// Agent messages in a chat (owner 2026-12-29, design A1): what other agents wrote to this one as
// bubbles, this agent's own answer smaller and set in under the message it answers, and updates
// that need no answer folded into one line. Pure model in HerdrKit so it is unit-tested on Linux.

/// One incoming message inside a Gitmoot note. `text` is nil when the note names only the number.
/// `from` is empty when the note names a message number without giving its sender.
public struct AgentIncomingMessage: Sendable, Equatable {
    public let id: String
    public let from: String
    public let text: String?
    public let truncated: Bool
    public let quiet: Bool

    public init(id: String, from: String, text: String?, truncated: Bool, quiet: Bool) {
        self.id = id
        self.from = from
        self.text = text
        self.truncated = truncated
        self.quiet = quiet
    }
}

/// One message the agent sent during a step, carrying the step's timestamp.
public struct AgentSentMessageItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let to: String
    public let replyTo: String?
    public let text: String?
    public let textTruncated: Bool
    public let tsMs: UInt64

    public init(_ sent: TranscriptSentMessage, tsMs: UInt64) {
        self.id = sent.id
        self.to = sent.to
        self.replyTo = sent.replyTo
        self.text = sent.text
        self.textTruncated = sent.textTruncated
        self.tsMs = tsMs
    }

    public init(
        id: String,
        to: String,
        replyTo: String? = nil,
        text: String? = nil,
        textTruncated: Bool = false,
        tsMs: UInt64 = 0
    ) {
        self.id = id
        self.to = to
        self.replyTo = replyTo
        self.text = text
        self.textTruncated = textTruncated
        self.tsMs = tsMs
    }
}

/// Neighbouring incoming messages by one named sender in a row; any answers belong to the last of them.
public struct AgentMessageExchange: Sendable, Equatable, Identifiable {
    /// Stable identity anchored on the first message in this exchange so adding a reply or
    /// splitting a neighbouring message does not rebuild existing bubbles.
    public let id: String
    public let from: String
    public var messages: [AgentIncomingMessage]
    public var answers: [AgentSentMessageItem]

    public init(
        id: String = "",
        from: String,
        messages: [AgentIncomingMessage],
        answers: [AgentSentMessageItem] = []
    ) {
        self.id = id.isEmpty ? (messages.first?.id ?? from) : id
        self.from = from
        self.messages = messages
        self.answers = answers
    }
}

/// Incoming messages (and their inline answers) rendered for a Gitmoot note.
public struct AgentMessagesRow: Sendable, Equatable, Identifiable {
    /// Stable row id: the original note entry's id.
    public let id: String
    public let tsMs: UInt64
    public let note: TranscriptNote
    public let exchanges: [AgentMessageExchange]

    public init(id: String, tsMs: UInt64, note: TranscriptNote, exchanges: [AgentMessageExchange]) {
        self.id = id
        self.tsMs = tsMs
        self.note = note
        self.exchanges = exchanges
    }
}

/// Sent messages not attached under a loaded incoming message, placed after the work that sent them.
public struct AgentSentRow: Sendable, Equatable, Identifiable {
    /// Stable row id: `"sent:<firstStepID>"`.
    public let id: String
    public let items: [AgentSentMessageItem]

    public init(id: String, items: [AgentSentMessageItem]) {
        self.id = id
        self.items = items
    }
}

/// One quiet incoming message paired with the note it came from (so tapping its sender opens that note's sheet).
public struct AgentQuietItem: Sendable, Equatable, Identifiable {
    /// Stable identity for SwiftUI lists, independent of position in the quiet row.
    public let id: String
    public let message: AgentIncomingMessage
    public let noteID: String
    public let tsMs: UInt64
    public let note: TranscriptNote

    /// Stable key for tracking whether a quiet row containing this item is open across refreshes.
    /// Keyed by message id (not the row's first note id) so the row stays open if its first item
    /// leaves when answered or an older quiet update arrives before it.
    public var openKey: String {
        message.id.isEmpty ? "quiet-note:\(noteID)" : "quiet-msg:\(message.id)"
    }

    public init(id: String = "", message: AgentIncomingMessage, noteID: String, tsMs: UInt64, note: TranscriptNote) {
        self.id = id.isEmpty ? (message.id.isEmpty ? "\(noteID):quiet" : "\(noteID):\(message.id)") : id
        self.message = message
        self.noteID = noteID
        self.tsMs = tsMs
        self.note = note
    }
}

/// Neighbouring messages that need no answer and got none, folded into one quiet row.
public struct AgentQuietRow: Sendable, Equatable, Identifiable {
    /// Stable row id: the note's own id when the note is quiet as a whole, else `"quiet:<noteID>"`.
    public let id: String
    public var items: [AgentQuietItem]

    public init(id: String, items: [AgentQuietItem]) {
        self.id = id
        self.items = items
    }

    /// True when any item in this quiet row is marked open in `expanded`.
    public func isOpen(in expanded: Set<String>) -> Bool {
        items.contains { expanded.contains($0.openKey) }
    }

    /// Toggles every item's `openKey` in `expanded` together.
    public func toggleOpen(in expanded: inout Set<String>) {
        if isOpen(in: expanded) {
            for item in items { expanded.remove(item.openKey) }
        } else {
            for item in items { expanded.insert(item.openKey) }
        }
    }
}

/// Input row for `AgentMessages.rows(_:)`.
public enum AgentMessageInput<Other: Equatable>: Equatable {
    /// A `TranscriptNote` with `source == .gitmoot`.
    case agentNote(id: String, tsMs: UInt64, note: TranscriptNote)
    /// A work block whose steps may carry `messages_sent`. `payload` is emitted unchanged before any free sent row.
    case work(steps: [TranscriptStepRow], payload: Other)
    /// Any other row, passed through unchanged.
    case other(Other)
}

/// Output row of `AgentMessages.rows(_:)`.
public enum AgentMessageOutput<Other: Equatable>: Equatable {
    case messages(AgentMessagesRow)
    case sent(AgentSentRow)
    case quiet(AgentQuietRow)
    case other(Other)
}

/// Result of folding a bubble's text.
public struct FoldedBubbleText: Sendable, Equatable {
    public let text: String
    public let folded: Bool

    public init(text: String, folded: Bool) {
        self.text = text
        self.folded = folded
    }
}

private struct AgentAnswerTarget: Hashable {
    let noteID: String
    let messageID: String
}

private enum AgentIntermediateRow<Other: Equatable> {
    case agentNote(id: String, tsMs: UInt64, note: TranscriptNote, messages: [AgentIncomingMessage])
    case sent(AgentSentRow)
    case other(Other)
}

public enum AgentMessages {
    /// A folded text ends near `foldAt`; a text only `foldSlack` longer shows whole.
    public static let foldAt = 180
    public static let foldSlack = 40

    /// Label shown when a note names a message number without giving a sender and the full
    /// message has not yet been loaded via `gitmoot.message.show`.
    public static let unknownSenderLabel = "Another agent"

    /// Gitmoot's own cut mark is the single character `…` at the end (optionally followed by
    /// Gitmoot's joining `.`). Three ASCII dots `...` are the author's and are NOT a cut.
    private static let truncatedEndRegex = try! NSRegularExpression(
        pattern: #"…\.?$"#,
        options: []
    )
    private static let brokenTailWordRegex = try! NSRegularExpression(
        pattern: #"\s+\S*…\.?$"#,
        options: []
    )
    private static let joiningDotRegex = try! NSRegularExpression(
        pattern: #"([^.][.!?]|\.\.\.)\.$"#,
        options: []
    )
    private static let quietKindRegex = try! NSRegularExpression(
        pattern: #"no answer needed|^notification$"#,
        options: [.caseInsensitive]
    )
    private static let markdownStripRegex = try! NSRegularExpression(
        pattern: #"```\w*|\*\*|`"#,
        options: []
    )
    private static let headingQuotePrefixRegex = try! NSRegularExpression(
        pattern: #"^\s{0,3}(?:#{1,6}|>)\s+"#,
        options: [.anchorsMatchLines]
    )
    private static let whitespaceCollapseRegex = try! NSRegularExpression(
        pattern: #"\s+"#,
        options: []
    )
    private static let trailingPunctuationRegex = try! NSRegularExpression(
        pattern: #"[\s,;:.–-]+$"#,
        options: []
    )

    /// Display name for a sender (`@system` -> `"Gitmoot"`, empty -> `"Another agent"`).
    public static func shownName(_ from: String) -> String {
        let trimmed = from.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return unknownSenderLabel }
        return trimmed == "@system" ? "Gitmoot" : trimmed
    }

    /// Summary label for a quiet row (`"1 quiet update"`, `"3 quiet updates"`).
    public static func quietSummary(count: Int) -> String {
        "\(count) quiet update\(count == 1 ? "" : "s")"
    }

    /// Drops a leading `<from>: ` prefix (case-insensitive) when the bubble already shows the sender above it.
    public static func stripSenderPrefix(_ text: String, from: String) -> String {
        let trimmed = from.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        let prefix = "\(trimmed): "
        if text.lowercased().hasPrefix(prefix.lowercased()) {
            return String(text.dropFirst(prefix.count))
        }
        return text
    }

    /// Extracts incoming messages from a Gitmoot note, applying cut detection (`…` / `….` at the end)
    /// and dropping Gitmoot's joining dot. When a note names a message number without giving a sender,
    /// `from` stays empty (unknown) rather than copying the note's joined sender list.
    public static func incomingMessages(from note: TranscriptNote) -> [AgentIncomingMessage] {
        let parsed = GitmootNoteParser.parse(note)
        let resolved = parsed.resolvedMessages
        // A message the note only numbers carries the note's first kind, not its own: never quiet.
        let described = Set(parsed.messages.map(\.id))
        // The note's own sender is one name: it says who wrote the only message, not which of several.
        let onlySender = resolved.count == 1 ? note.from?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : ""
        if !resolved.isEmpty {
            return resolved.map { msg in
                let parsedPreview = parsedText(msg.excerpt)
                let kind = msg.kind ?? ""
                let isQuiet = described.contains(msg.id) && matches(quietKindRegex, in: kind)
                let sender = msg.from?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return AgentIncomingMessage(
                    id: msg.id,
                    from: sender.isEmpty ? onlySender : sender,
                    text: parsedPreview.text,
                    truncated: parsedPreview.truncated,
                    quiet: isQuiet
                )
            }
        }
        let fallbackSender = parsed.senderLabel(fallbackTitle: "")
        let bodyTrimmed = note.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackText: String?
        if !bodyTrimmed.isEmpty {
            fallbackText = bodyTrimmed
        } else if !parsed.cardExcerpt.isEmpty {
            fallbackText = parsed.cardExcerpt
        } else {
            fallbackText = nil
        }
        return [AgentIncomingMessage(
            id: "",
            from: fallbackSender,
            text: fallbackText,
            truncated: false,
            quiet: false
        )]
    }

    /// Parses one Gitmoot preview excerpt: detects server truncation ONLY on Gitmoot's single-character
    /// ellipsis (`…` or `….`), drops the broken last word on a cut preview, and drops Gitmoot's
    /// joining `.` on a whole sentence. Three dots (`...`) belong to the author and stay untouched.
    public static func parsedText(_ excerpt: String) -> (text: String?, truncated: Bool) {
        let normalized = replace(whitespaceCollapseRegex, in: excerpt, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let truncated = matches(truncatedEndRegex, in: normalized)
        let cleaned: String
        if truncated {
            cleaned = replace(brokenTailWordRegex, in: normalized, with: "…")
        } else {
            cleaned = replace(joiningDotRegex, in: normalized, with: "$1")
        }
        return (cleaned.isEmpty ? nil : cleaned, truncated)
    }

    /// Transforms chat rows so answers go under the latest note that named the message before the
    /// reply (never duplicated under earlier or later notes), other sent messages get a row after
    /// the work that sent them, neighbouring messages by one named sender share an exchange (unknown
    /// senders are never grouped), and neighbouring quiet updates that received no answer share one
    /// quiet row.
    public static func rows<Other: Equatable>(_ input: [AgentMessageInput<Other>]) -> [AgentMessageOutput<Other>] {
        var latestNoteOf: [String: String] = [:]
        var answers: [AgentAnswerTarget: [AgentSentMessageItem]] = [:]

        var intermediate: [AgentIntermediateRow<Other>] = []
        intermediate.reserveCapacity(input.count)

        for row in input {
            switch row {
            case .agentNote(let id, let tsMs, let note):
                let messages = incomingMessages(from: note)
                for m in messages where !m.id.isEmpty {
                    latestNoteOf[m.id] = id
                }
                intermediate.append(.agentNote(id: id, tsMs: tsMs, note: note, messages: messages))
            case .work(let steps, let payload):
                intermediate.append(.other(payload))
                var free: [AgentSentMessageItem] = []
                var firstStepID = ""
                for step in steps {
                    for sent in step.messagesSent {
                        let item = AgentSentMessageItem(sent, tsMs: step.tsMs)
                        if let replyTo = sent.replyTo, let targetNoteID = latestNoteOf[replyTo] {
                            let target = AgentAnswerTarget(noteID: targetNoteID, messageID: replyTo)
                            answers[target, default: []].append(item)
                        } else {
                            if firstStepID.isEmpty { firstStepID = step.id }
                            free.append(item)
                        }
                    }
                }
                if !free.isEmpty {
                    intermediate.append(.sent(AgentSentRow(id: "sent:\(firstStepID)", items: free)))
                }
            case .other(let payload):
                intermediate.append(.other(payload))
            }
        }

        var done: [AgentMessageOutput<Other>] = []
        done.reserveCapacity(intermediate.count)

        for row in intermediate {
            switch row {
            case .sent(let sentRow):
                done.append(.sent(sentRow))
            case .other(let payload):
                done.append(.other(payload))
            case .agentNote(let id, let tsMs, let note, let messages):
                var quiet: [(index: Int, message: AgentIncomingMessage)] = []
                var loud: [(index: Int, message: AgentIncomingMessage)] = []
                for (index, message) in messages.enumerated() {
                    let target = AgentAnswerTarget(noteID: id, messageID: message.id)
                    let hasAnswer = !message.id.isEmpty && !(answers[target]?.isEmpty ?? true)
                    if message.quiet && !hasAnswer {
                        quiet.append((index, message))
                    } else {
                        loud.append((index, message))
                    }
                }
                if !loud.isEmpty {
                    var exchanges: [AgentMessageExchange] = []
                    var seenExchangeIDs: [String: Int] = [:]
                    for (index, message) in loud {
                        let target = AgentAnswerTarget(noteID: id, messageID: message.id)
                        let replied = message.id.isEmpty ? [] : (answers[target] ?? [])
                        if var last = exchanges.last,
                           !message.from.isEmpty,
                           last.from == message.from,
                           last.answers.isEmpty {
                            last.messages.append(message)
                            last.answers = replied
                            exchanges[exchanges.count - 1] = last
                        } else {
                            let baseID = message.id.isEmpty ? "\(id):ex:\(index)" : "\(id):\(message.id)"
                            let count = seenExchangeIDs[baseID, default: 0]
                            seenExchangeIDs[baseID] = count + 1
                            let exchangeID = count == 0 ? baseID : "\(baseID)#\(count)"
                            exchanges.append(AgentMessageExchange(
                                id: exchangeID,
                                from: message.from,
                                messages: [message],
                                answers: replied
                            ))
                        }
                    }
                    done.append(.messages(AgentMessagesRow(
                        id: id,
                        tsMs: tsMs,
                        note: note,
                        exchanges: exchanges
                    )))
                }
                if !quiet.isEmpty {
                    var seenQuietIDs: [String: Int] = [:]
                    let items: [AgentQuietItem] = quiet.map { (index, message) in
                        let baseID = message.id.isEmpty ? "\(id):q:\(index)" : "\(id):\(message.id)"
                        let count = seenQuietIDs[baseID, default: 0]
                        seenQuietIDs[baseID] = count + 1
                        let itemID = count == 0 ? baseID : "\(baseID)#\(count)"
                        return AgentQuietItem(id: itemID, message: message, noteID: id, tsMs: tsMs, note: note)
                    }
                    if case .quiet(var lastQuiet) = done.last {
                        lastQuiet.items.append(contentsOf: items)
                        done[done.count - 1] = .quiet(lastQuiet)
                    } else {
                        // A note that is quiet as a whole keeps its own row id, so the reader's place survives.
                        let quietID = loud.isEmpty ? id : "quiet:\(id)"
                        done.append(.quiet(AgentQuietRow(id: quietID, items: items)))
                    }
                }
            }
        }

        return done
    }

    /// The text a bubble shows folded: one paragraph without markdown marks, cut between words near 180 chars
    /// when longer than 220 chars.
    public static func foldedText(_ text: String) -> FoldedBubbleText {
        var plain = replace(markdownStripRegex, in: text, with: "")
        plain = replace(headingQuotePrefixRegex, in: plain, with: "")
        plain = replace(whitespaceCollapseRegex, in: plain, with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if plain.count <= foldAt + foldSlack {
            return FoldedBubbleText(text: plain, folded: false)
        }
        let cutIndex = plain.index(plain.startIndex, offsetBy: foldAt)
        let prefix = plain[..<cutIndex]
        let cutAt: String.Index
        if let space = prefix.lastIndex(of: " "),
           plain.distance(from: plain.startIndex, to: space) > foldAt / 2 {
            cutAt = space
        } else {
            cutAt = cutIndex
        }
        let head = replace(trailingPunctuationRegex, in: String(plain[..<cutAt]), with: "")
        return FoldedBubbleText(text: "\(head)…", folded: true)
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
