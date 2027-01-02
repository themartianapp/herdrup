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
    /// Non-nil when this message is a bare quiet task mark (e.g. `"Accepted the task"`), so a
    /// quiet row holding only this item can name what happened instead of `"1 quiet update"`.
    public let update: String?

    public init(id: String, from: String, text: String?, truncated: Bool, quiet: Bool, update: String? = nil) {
        self.id = id
        self.from = from
        self.text = text
        self.truncated = truncated
        self.quiet = quiet
        self.update = update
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
    /// True when the row directly above is a messages row whose last exchange has the same named
    /// sender and no answers, and fewer than 5 minutes have passed since that sender's name was
    /// last drawn.
    public let goesOn: Bool

    public init(
        id: String,
        tsMs: UInt64,
        note: TranscriptNote,
        exchanges: [AgentMessageExchange],
        goesOn: Bool = false
    ) {
        self.id = id
        self.tsMs = tsMs
        self.note = note
        self.exchanges = exchanges
        self.goesOn = goesOn
    }

    /// What search reads of this row: its senders, what they said and the answers. The note's own
    /// text, which holds the same words again, only when nothing could be read from it.
    public var searchText: String {
        var parts: [String] = []
        for exchange in exchanges {
            parts.append(exchange.from)
            parts += exchange.messages.compactMap(\.text)
            parts += exchange.answers.compactMap(\.text)
        }
        if !exchanges.contains(where: { $0.messages.contains { $0.text != nil } }), !note.body.isEmpty {
            parts.append(note.body)
        }
        return parts.joined(separator: "\n")
    }

    /// Returns a copy of this row with `goesOn` cleared so the first drawn row in a window
    /// always names its sender.
    public func namingSender() -> AgentMessagesRow {
        guard goesOn else { return self }
        return AgentMessagesRow(id: id, tsMs: tsMs, note: note, exchanges: exchanges, goesOn: false)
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
    /// Keyed by both note id and message id so unparsed notes (empty message id) and reminders
    /// naming the same message twice never collide.
    public var openKey: String {
        "quiet:\(noteID):\(message.id)"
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

    /// Every id this row has had or can get: messages loaded above it join it and name it.
    public var rowIDs: [String] {
        [id] + items.flatMap { [$0.noteID, "quiet:\($0.noteID)"] }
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

/// One inner row inside a folded `AgentGroupRow`.
public enum AgentGroupPart: Sendable, Equatable, Identifiable {
    case messages(AgentMessagesRow)
    case sent(AgentSentRow)
    case quiet(AgentQuietRow)

    public var id: String {
        switch self {
        case .messages(let row): return row.id
        case .sent(let row): return row.id
        case .quiet(let row): return row.id
        }
    }

    /// Every id this part has or would have as a row of its own.
    public var rowIDs: [String] {
        switch self {
        case .messages(let row): return [row.id]
        case .sent(let row): return [row.id]
        case .quiet(let row): return row.rowIDs
        }
    }
}

/// A run of neighbouring agent rows (incoming messages, answers, sent messages, quiet updates)
/// folded into one line until the reader opens it.
public struct AgentGroupRow: Sendable, Equatable, Identifiable {
    /// Stable row id: the id of its first inner row.
    public let id: String
    public var rows: [AgentGroupPart]

    public init(id: String, rows: [AgentGroupPart]) {
        self.id = id
        self.rows = rows
    }

    /// Stable open-state keys for every message in this group, keyed by both note/row id and
    /// message id so unparsed notes and reminders never collide, while an opened group stays open
    /// when a message joins it, when an earlier message is loaded before it, or on redraw.
    public var openKeys: [String] {
        rows.flatMap { part -> [String] in
            switch part {
            case .sent(let row):
                return row.items.map { "group:\(row.id):\($0.id)" }
            case .quiet(let row):
                return row.items.map { "group:\($0.noteID):\($0.message.id)" }
            case .messages(let row):
                return row.exchanges.flatMap { exchange in
                    exchange.messages.map { "group:\(row.id):\($0.id)" }
                }
            }
        }
    }

    /// True when this group contains only messages this agent sent (no incoming or quiet rows).
    public var isSentOnly: Bool {
        !rows.isEmpty && rows.allSatisfy {
            if case .sent = $0 { return true }
            return false
        }
    }

    /// True when any message in this group is marked open in `expanded`.
    public func isOpen(in expanded: Set<String>) -> Bool {
        openKeys.contains { expanded.contains($0) }
    }

    /// Marks every message in this group open or closed in `expanded`.
    public func setOpen(_ open: Bool, in expanded: inout Set<String>) {
        if open {
            for key in openKeys { expanded.insert(key) }
        } else {
            for key in openKeys { expanded.remove(key) }
        }
    }

    /// Toggles this group's open state in `expanded`.
    public func toggleOpen(in expanded: inout Set<String>) {
        setOpen(!isOpen(in: expanded), in: &expanded)
    }

    /// When this group is already open, records any newly joined messages in `expanded` too.
    public func syncOpenKeys(in expanded: inout Set<String>) {
        guard isOpen(in: expanded) else { return }
        for key in openKeys { expanded.insert(key) }
    }
}

/// Summary line for a folded `AgentGroupRow`.
public struct AgentGroupWords: Sendable, Equatable {
    public let faces: [String]
    public let count: String
    public let who: String

    public init(faces: [String], count: String, who: String) {
        self.faces = faces
        self.count = count
        self.who = who
    }
}

/// Outcome state of a background job note (`async_result`).
public enum AgentJobState: Sendable, Equatable {
    case finished
    case failed
    case ended
}

/// How the background job (or jobs) of an `async_result` note ended.
public struct AgentJobWords: Sendable, Equatable {
    public let text: String
    /// The word in `text` for how it went: "finished", "failed", "stopped" or "ended".
    public let ending: String
    public let state: AgentJobState

    public var failed: Bool { state == .failed }

    public init(text: String, ending: String, state: AgentJobState) {
        self.text = text
        self.ending = ending
        self.state = state
    }
}

/// Where an open group, or one part of it, stands to the text being read (at the viewport's top).
/// What comes into the group above that text moves it; `shift` is by how much. Every `minY` and
/// `maxY` is in the chat's scroll space, whose origin is where that text begins: below the
/// floating header.
public struct AgentFoldPlace: Sendable, Equatable {
    /// The edge the read text hangs on: a part's own top in its group, or a whole group's height.
    public let edge: Double
    /// The text being read is in this part, or below this group.
    public let holdsReader: Bool

    /// A part of an open group. Parts tile the group, `spacing` belonging to the part under it.
    public static func part(topInGroup: Double, minY: Double, maxY: Double, spacing: Double) -> Self {
        Self(edge: topInGroup, holdsReader: minY - spacing <= 0 && 0 < maxY)
    }

    /// An open group as a whole, for a reader further down in the chat.
    public static func group(height: Double, maxY: Double) -> Self {
        Self(edge: height, holdsReader: maxY <= 0)
    }

    /// A picture that replaces its placeholder. It grows at its bottom, so a picture that begins
    /// above the text being read moves that text, also while its lower part is still on screen.
    public static func picture(height: Double, minY: Double) -> Self {
        Self(edge: height, holdsReader: minY < 0)
    }

    /// How far the read text moved since `before`, which the chat's offset has to follow.
    public func shift(since before: Self) -> Double {
        before.holdsReader ? edge - before.edge : 0
    }
}

/// Tracks whether the chat followed its end before an agent fold or bubble began to open or close,
/// so closing at the chat's end resumes following its end whatever came in meanwhile, while the
/// reader's own scroll clears that memory.
public struct AgentFoldScrollHold: Sendable, Equatable {
    public private(set) var now = false
    public private(set) var before = false

    public init() {}

    /// Called when a fold or bubble begins to open or close.
    public mutating func begin(followingEnd: Bool) {
        now = followingEnd
        before = before || now
    }

    /// Called when the reader scrolls the chat themselves.
    public mutating func readerScrolled() {
        now = false
        before = false
    }

    /// Called when the resize finishes (with motion or under Reduce Motion).
    /// `slack`: how much taller a closed message may be than before it was opened (its short text
    /// ends at a word, the cut one it replaces up to two lines earlier).
    /// Returns whether the chat should follow its end again.
    public mutating func finish(opening: Bool, isAtBottom: Bool, distanceFromBottom: Double, slack: Double) -> Bool {
        if !opening && (now || (before && distanceFromBottom <= slack)) {
            now = false
            before = false
            return true
        }
        if isAtBottom {
            now = false
            before = false
            return true
        }
        now = false
        return false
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

/// What each Gitmoot note of one chat was read as, kept from one `AgentMessages.rows(_:)` to the
/// next: a chat rebuilds its rows on every step, and reading all its notes anew each time takes
/// longer than a frame in a long chat. A note is read again only when it changed.
public final class AgentNoteReader {
    fileprivate var notes: [String: (note: TranscriptNote, messages: [AgentIncomingMessage])] = [:]

    public init() {}
}

/// Output row of `AgentMessages.rows(_:)`.
public enum AgentMessageOutput<Other: Equatable>: Equatable {
    case messages(AgentMessagesRow)
    case sent(AgentSentRow)
    case quiet(AgentQuietRow)
    case group(AgentGroupRow)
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

/// Result of stripping a leading Gitmoot `[org:<kind> ...]` mark from a message's text.
public struct AgentMessageWithoutMark: Sendable, Equatable {
    public let mark: String?
    public let text: String

    public init(mark: String?, text: String) {
        self.mark = mark
        self.text = text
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
    /// A folded text ends near `foldAt` (about two lines); a text only `foldSlack` longer shows whole.
    public static let foldAt = 120
    public static let foldSlack = 40

    /// Label shown when a note names a message number without giving a sender and the full
    /// message has not yet been loaded via `gitmoot.message.show`.
    public static let unknownSenderLabel = "Another agent"

    /// What Gitmoot's marks at the start of a message say, in words.
    public static let marks: [String: String] = [
        "directive": "New task",
        "directive-ack": "Accepted the task",
        "directive-delivered": "Got the task",
        "directive-done": "Finished the task",
        "directive-cancel": "Cancelled the task",
        "directive-exhausted": "The task was not picked up",
        "escalate": "Needs a decision",
        "escalate-resolved": "Decision made",
    ]
    /// The marks that ask for something: never folded into a quiet update, even without a text.
    public static let askMarks: Set<String> = Set(["directive", "escalate"].compactMap { marks[$0] })

    private static let leadingMarkRegex = try! NSRegularExpression(
        pattern: #"^\s*\[org:([a-z-]+)(?:\s+\w+=[^\s\]]*)*\s*\]\s*"#,
        options: []
    )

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
    private static let jobResumeLeadRegex = try! NSRegularExpression(
        pattern: #"^\s*Resume your work[^\n]*\n?"#,
        options: []
    )
    private static let jobCountRegex = try! NSRegularExpression(
        pattern: #"^(\d+) background jobs\b"#,
        options: [.caseInsensitive]
    )
    private static let jobStoppedShortRegex = try! NSRegularExpression(
        pattern: #"^(timed out after [\d.]+s|killed by [A-Z]+\d*)$"#,
        options: []
    )
    private static let jobSectionHeaderRegex = try! NSRegularExpression(
        pattern: #"^── Job [^\n]*"#,
        options: [.anchorsMatchLines]
    )
    private static let serviceEndRegex = try! NSRegularExpression(
        pattern: #"^Supervised process (\S+) (exited|failed)\b(?: with exit code (-?\d+))?"#,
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

    /// Summary label for a quiet row. When it holds a single bare task mark, names the sender
    /// and what happened (e.g. `"profiler accepted the task"`); otherwise `"<n> quiet update(s)"`.
    public static func quietSummary(
        for items: [AgentQuietItem],
        resolvedSender: (AgentQuietItem) -> String = { shownName($0.message.from) }
    ) -> String {
        if items.count == 1,
           let only = items.first,
           let update = only.message.update,
           let first = update.first {
            let happened = first.lowercased() + update.dropFirst()
            return "\(resolvedSender(only)) \(happened)"
        }
        return quietSummary(count: items.count)
    }

    /// Strips a leading Gitmoot `[org:<kind> key=value ...]` mark and returns its words (nil if
    /// the kind is unknown). A mark further on in a text stays untouched.
    public static func withoutMark(_ text: String) -> AgentMessageWithoutMark {
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = leadingMarkRegex.firstMatch(in: text, range: nsRange),
              let fullRange = Range(match.range, in: text),
              let kindRange = Range(match.range(at: 1), in: text) else {
            return AgentMessageWithoutMark(mark: nil, text: text)
        }
        let kind = String(text[kindRange])
        let rest = String(text[fullRange.upperBound...])
        return AgentMessageWithoutMark(mark: marks[kind], text: rest)
    }

    /// Row IDs in `current` that arrived after the last row ID that stood in `before`.
    /// Empty when no row from `before` appears in `current` (chat just opened or window replaced)
    /// or when rows were only prepended above (loading older history).
    public static func arrivedRowIDs(before: Set<String>, current: [String]) -> [String] {
        guard let last = current.lastIndex(where: { before.contains($0) }) else { return [] }
        let next = current.index(after: last)
        return next < current.endIndex ? Array(current[next...]) : []
    }

    /// Stable identity key for one bubble inside a messages row.
    public static func bubblePartKey(noteID: String, message: AgentIncomingMessage, occurrence: Int = 0) -> String {
        let base = message.id.isEmpty ? "bubble:\(noteID):text:\(message.text ?? "")" : "bubble:\(noteID):\(message.id)"
        return occurrence == 0 ? base : "\(base)#\(occurrence)"
    }

    /// Stable identity key for one inline answer inside a messages row.
    public static func answerPartKey(noteID: String, answerID: String, occurrence: Int = 0) -> String {
        let base = "answer:\(noteID):\(answerID)"
        return occurrence == 0 ? base : "\(base)#\(occurrence)"
    }

    /// Stable identity key for one item inside a sent row.
    public static func sentPartKey(rowID: String, itemID: String, occurrence: Int = 0) -> String {
        let base = "sent:\(rowID):\(itemID)"
        return occurrence == 0 ? base : "\(base)#\(occurrence)"
    }

    /// Part keys in `after` that did not already stand in `before`, in display order.
    /// A bubble that moved to a line of its own because an earlier message was answered keeps the
    /// same bubble key and is not returned as arrived; only genuinely new bubbles and answers are.
    public static func arrivedPartKeys(before: AgentMessagesRow, after: AgentMessagesRow) -> [String] {
        let stood = Set(orderedPartKeys(in: before))
        return orderedPartKeys(in: after).filter { !stood.contains($0) }
    }

    /// Sent-item keys in `after` that did not already stand in `before`, in display order.
    public static func arrivedPartKeys(before: AgentSentRow, after: AgentSentRow) -> [String] {
        let stood = Set(partKeys(in: before))
        return partKeys(in: after).filter { !stood.contains($0) }
    }

    /// Part keys in `after` that did not already stand in `before`, in display order.
    public static func arrivedPartKeys(before: AgentGroupRow, after: AgentGroupRow) -> [String] {
        let stood = Set(orderedPartKeys(in: before))
        return orderedPartKeys(in: after).filter { !stood.contains($0) }
    }

    private static func orderedPartKeys(in group: AgentGroupRow) -> [String] {
        var keys: [String] = []
        for part in group.rows {
            switch part {
            case .messages(let row):
                keys.append(contentsOf: orderedPartKeys(in: row))
            case .sent(let row):
                keys.append(contentsOf: partKeys(in: row))
            case .quiet(let row):
                var seen: [String: Int] = [:]
                for item in row.items {
                    let raw = bubblePartKey(noteID: item.noteID, message: item.message)
                    let occ = seen[raw, default: 0]
                    seen[raw] = occ + 1
                    keys.append(bubblePartKey(noteID: item.noteID, message: item.message, occurrence: occ))
                }
            }
        }
        return keys
    }

    /// Summary line for a folded `AgentGroupRow`: count is received + own replies + own sent;
    /// `"from"` only received, `"to"` only sent, `"with"` when the agent replied or sent alongside
    /// incoming messages (listing senders AND recipients together, senders first); more than three
    /// names become two names `"and N more"`; one lone bare task mark keeps its words without a count.
    public static func groupWords(
        for row: AgentGroupRow,
        own: String,
        nameOf: (AgentIncomingMessage) -> String = { shownName($0.from) }
    ) -> AgentGroupWords {
        var from: [String] = []
        var fromSeen = Set<String>()
        var to: [String] = []
        var toSeen = Set<String>()
        var received = 0
        var written = 0
        var update: String?

        for part in row.rows {
            switch part {
            case .sent(let sentRow):
                for item in sentRow.items {
                    let recipient = shownName(item.to)
                    if toSeen.insert(recipient).inserted { to.append(recipient) }
                    written += 1
                }
            case .quiet(let quietRow):
                for item in quietRow.items {
                    let sender = nameOf(item.message)
                    if fromSeen.insert(sender).inserted { from.append(sender) }
                    received += 1
                    update = item.message.update
                }
            case .messages(let messagesRow):
                for exchange in messagesRow.exchanges {
                    for message in exchange.messages {
                        let sender = nameOf(message)
                        if fromSeen.insert(sender).inserted { from.append(sender) }
                        received += 1
                        update = message.update
                    }
                    for answer in exchange.answers {
                        let recipient = shownName(answer.to)
                        if toSeen.insert(recipient).inserted { to.append(recipient) }
                        written += 1
                    }
                }
            }
        }

        let count = received + written
        let names: [String]
        if !from.isEmpty && written > 0 {
            names = from + to.filter { !fromSeen.contains($0) }
        } else if !from.isEmpty {
            names = from
        } else {
            names = to
        }

        if count == 1, let update, let first = update.first, let sender = names.first {
            let happened = first.lowercased() + update.dropFirst()
            return AgentGroupWords(faces: names, count: "", who: "\(sender) \(happened)")
        }

        let shown = names.count > 3 ? Array(names.prefix(2)) + ["\(names.count - 2) more"] : names
        let list: String
        if shown.count > 1 {
            list = "\(shown.dropLast().joined(separator: ", ")) and \(shown.last!)"
        } else {
            list = shown.first ?? ""
        }
        let preposition = from.isEmpty ? "to" : (written > 0 ? "with" : "from")
        let faces = from.isEmpty ? [own] : names
        let countLabel = "\(count) message\(count == 1 ? "" : "s")"
        return AgentGroupWords(faces: faces, count: countLabel, who: "\(preposition) \(list)")
    }

    /// How one job ended (`completed`, `failed` or `cancelled`) by its part of the note's text, for a
    /// server that does not say (`job_statuses`). omp closes a job's text with lines in brackets, a
    /// failed command's code or its timeout among them. A command left running says it on its first
    /// line (`exit 1`, `timed out after 6s`, `killed by TERM`, `cancelled`) and closes with
    /// `Output: <where it is>` if it wrote any; without that line, the first one is the command's
    /// own. Nil where no such line tells, which is not a success: most texts just end.
    private static func jobEndInText(_ part: String) -> String? {
        let lines = replace(jobResumeLeadRegex, in: part, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        func end(_ line: String, _ prefix: String, _ suffix: String) -> String? {
            guard line.hasPrefix(prefix), line.hasSuffix(suffix),
                  let code = Int(line.dropFirst(prefix.count).dropLast(suffix.count)) else { return nil }
            return code == 0 ? "completed" : "failed"
        }
        func timedOut(_ line: String) -> Bool {
            let line = line.lowercased()
            return line.hasSuffix("]")
                && (line.hasPrefix("[timed out after ") || line.hasPrefix("[command timed out after "))
        }
        for line in lines.reversed() {
            if let known = end(line, "[exit code ", "]") { return known }
            if timedOut(line) { return "failed" }
            if !line.isEmpty, !(line.hasPrefix("[") && line.hasSuffix("]")) { break }
        }
        guard let first = lines.first, let last = lines.last else { return nil }
        if timedOut(first) { return "failed" }
        guard lines.count == 1 || last.hasPrefix("Output: ") else { return nil }
        if first == "cancelled" { return first }
        let stoppedShort = jobStoppedShortRegex
            .firstMatch(in: first, range: NSRange(first.startIndex..., in: first)) != nil
        return end(first, "exit ", "") ?? (stoppedShort ? "failed" : nil)
    }

    /// The end of a supervised process, which omp tells in the title of a note of its own.
    public static func serviceEnd(title: String) -> (name: String, end: String?)? {
        let range = NSRange(title.startIndex..., in: title)
        guard let match = serviceEndRegex.firstMatch(in: title, range: range),
              let nameRange = Range(match.range(at: 1), in: title),
              let verbRange = Range(match.range(at: 2), in: title) else { return nil }
        let name = String(title[nameRange])
        let verb = String(title[verbRange])
        let code = Range(match.range(at: 3), in: title).map { String(title[$0]) }
        let end: String?
        if verb == "failed" || (code.flatMap(Int.init).map { $0 != 0 } ?? false) {
            end = "failed"
        } else if code != nil {
            end = "completed"
        } else {
            end = nil
        }
        return (name, end)
    }

    private static let serviceEndLineRegex = try! NSRegularExpression(
        pattern: #"^Supervised process \S+ (?:exited|failed)\b.*$"#,
        options: [.anchorsMatchLines]
    )

    /// The endings of supervised processes a note holds, each as a note of its own: omp puts those
    /// that come together into one, a line each.
    public static func serviceEnds(note: TranscriptNote) -> [TranscriptNote] {
        guard serviceEnd(title: note.title) != nil else { return [] }
        let body = note.body
        let lines = serviceEndLineRegex.matches(in: body, range: NSRange(body.startIndex..., in: body))
            .compactMap { Range($0.range, in: body) }
        guard !lines.isEmpty else { return [note] }
        func part(_ title: String, _ text: Substring) -> TranscriptNote {
            TranscriptNote(source: note.source, title: title, from: note.from,
                           body: text.trimmingCharacters(in: .whitespacesAndNewlines), messageIDs: note.messageIDs)
        }
        return [part(note.title, body[..<lines[0].lowerBound])] + lines.enumerated().map { index, line in
            let end = index + 1 < lines.count ? lines[index + 1].lowerBound : body.endIndex
            return part(String(body[line]), body[line.upperBound..<end])
        }
    }

    /// How the background job (or jobs) of an `async_result` note, or a supervised process, ended.
    /// `.ended` when nothing says how one of them did, unless another is known to have failed.
    public static func jobWords(title: String, body: String, statuses: [String] = []) -> AgentJobWords {
        let titleRange = NSRange(title.startIndex..., in: title)
        let many = jobCountRegex.firstMatch(in: title, range: titleRange)
            .flatMap { Range($0.range(at: 1), in: title) }
            .flatMap { Int(title[$0]) } ?? 1

        var parts = [body]
        if many > 1 {
            let headers = jobSectionHeaderRegex
                .matches(in: body, range: NSRange(body.startIndex..., in: body))
                .compactMap { Range($0.range, in: body) }
            parts = headers.enumerated().map { index, header in
                String(body[header.upperBound..<(index + 1 < headers.count ? headers[index + 1].lowerBound : body.endIndex)])
            }
        }
        let ends: [String?]
        if let service = serviceEnd(title: title) {
            ends = [service.end]
        } else if statuses.count == many {
            ends = statuses.map { Optional($0) }
        } else if parts.count <= many {
            ends = parts.map(jobEndInText)
        } else {
            ends = []
        }
        let failed = ends.filter { $0 == "failed" }.count
        let stopped = ends.filter { $0 == "cancelled" }.count
        let known = ends.filter { $0 == "completed" }.count + failed + stopped == many
        let done = known && stopped == 0
        let state: AgentJobState = failed > 0 ? .failed : done ? .finished : .ended
        let verb = done ? "finished" : "ended"
        if many > 1 {
            let failures = failed > 0 ? ", \(failed) failed" : ""
            let stops = stopped > 0 ? ", \(stopped) stopped" : ""
            return AgentJobWords(
                text: "\(many) background jobs \(verb)\(failures)\(stops)", ending: verb, state: state)
        }
        let ending = failed > 0 ? "failed" : stopped > 0 ? "stopped" : verb
        return AgentJobWords(text: "Background job \(ending)", ending: ending, state: state)
    }

    public static func jobWords(for note: TranscriptNote) -> AgentJobWords {
        jobWords(title: note.title, body: note.body, statuses: note.jobStatuses)
    }

    /// The keys of each exchange's bubbles and answers, in display order.
    public static func partKeys(in row: AgentMessagesRow) -> [(bubbles: [String], answers: [String])] {
        var seenBubbles: [String: Int] = [:]
        var seenAnswers: [String: Int] = [:]
        return row.exchanges.map { exchange in
            let bubbles = exchange.messages.map { message -> String in
                let raw = bubblePartKey(noteID: row.id, message: message)
                let occ = seenBubbles[raw, default: 0]
                seenBubbles[raw] = occ + 1
                return bubblePartKey(noteID: row.id, message: message, occurrence: occ)
            }
            let answers = exchange.answers.map { answer -> String in
                let raw = answerPartKey(noteID: row.id, answerID: answer.id)
                let occ = seenAnswers[raw, default: 0]
                seenAnswers[raw] = occ + 1
                return answerPartKey(noteID: row.id, answerID: answer.id, occurrence: occ)
            }
            return (bubbles, answers)
        }
    }

    private static func orderedPartKeys(in row: AgentMessagesRow) -> [String] {
        partKeys(in: row).flatMap { $0.bubbles + $0.answers }
    }

    /// The key of each item, in display order.
    public static func partKeys(in row: AgentSentRow) -> [String] {
        var keys: [String] = []
        var seen: [String: Int] = [:]
        for item in row.items {
            let raw = sentPartKey(rowID: row.id, itemID: item.id)
            let occ = seen[raw, default: 0]
            seen[raw] = occ + 1
            keys.append(sentPartKey(rowID: row.id, itemID: item.id, occurrence: occ))
        }
        return keys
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
                let said = withoutMark(parsedPreview.text ?? "")
                // A mark alone is a quiet update unless it asks for something (directive/escalate).
                let update: String? = (said.text.isEmpty && said.mark != nil && !askMarks.contains(said.mark!)) ? said.mark : nil
                let kind = msg.kind ?? ""
                let isQuiet = update != nil || (described.contains(msg.id) && matches(quietKindRegex, in: kind))
                let sender = msg.from?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return AgentIncomingMessage(
                    id: msg.id,
                    from: sender.isEmpty ? onlySender : sender,
                    text: parsedPreview.text,
                    truncated: parsedPreview.truncated,
                    quiet: isQuiet,
                    update: update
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
    public static func rows<Other: Equatable>(
        _ input: [AgentMessageInput<Other>],
        folded: Bool = false,
        reader: AgentNoteReader = AgentNoteReader()
    ) -> [AgentMessageOutput<Other>] {
        let read = reader.notes
        reader.notes = [:]
        var latestNoteOf: [String: String] = [:]
        var answers: [AgentAnswerTarget: [AgentSentMessageItem]] = [:]

        var intermediate: [AgentIntermediateRow<Other>] = []
        intermediate.reserveCapacity(input.count)

        for row in input {
            switch row {
            case .agentNote(let id, let tsMs, let note):
                let messages: [AgentIncomingMessage]
                if let before = read[id], before.note == note {
                    messages = before.messages
                } else {
                    messages = incomingMessages(from: note)
                }
                reader.notes[id] = (note, messages)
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
        /// When the name now standing above was last drawn.
        var namedAt: UInt64 = 0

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
                    var goesOn = false
                    if case .messages(let above) = done.last,
                       let before = above.exchanges.last,
                       let first = exchanges.first,
                       !before.from.isEmpty,
                       before.from == first.from,
                       before.answers.isEmpty {
                        let delta = tsMs >= namedAt ? tsMs - namedAt : namedAt - tsMs
                        goesOn = delta < 5 * 60_000
                    }
                    if !goesOn || exchanges.count > 1 {
                        namedAt = tsMs
                    }
                    done.append(.messages(AgentMessagesRow(
                        id: id,
                        tsMs: tsMs,
                        note: note,
                        exchanges: exchanges,
                        goesOn: goesOn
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

        return folded ? groupedRows(done) : done
    }

    private static func groupedRows<Other: Equatable>(
        _ rows: [AgentMessageOutput<Other>]
    ) -> [AgentMessageOutput<Other>] {
        var out: [AgentMessageOutput<Other>] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            let part: AgentGroupPart?
            switch row {
            case .messages(let r): part = .messages(r)
            case .sent(let r): part = .sent(r)
            case .quiet(let r): part = .quiet(r)
            case .group, .other: part = nil
            }
            if let part {
                if case .group(var lastGroup) = out.last {
                    lastGroup.rows.append(part)
                    out[out.count - 1] = .group(lastGroup)
                } else {
                    out.append(.group(AgentGroupRow(id: part.id, rows: [part])))
                }
            } else {
                out.append(row)
            }
        }
        return out
    }

    /// The text a bubble shows folded: one paragraph without markdown marks, cut between words near 120 chars
    /// when longer than 160 chars.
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

extension TranscriptNote {
    /// The note in one line, for its row and for the sheet its row opens: how a background job
    /// ended, a notice in omp's own words without the end that leads to the text under them, else
    /// its title ("Review approved · herdr #305 · from herdr-kimi-review").
    public var heading: String {
        var title = title
        switch source {
        case .asyncResult: return AgentMessages.jobWords(for: self).text
        case .gitmoot, .advisor: break
        case .other:
            let services = AgentMessages.serviceEnds(note: self)
            if services.count > 1 {
                let failed = services.filter { AgentMessages.serviceEnd(title: $0.title)?.end == "failed" }.count
                return "\(services.count) supervised processes ended" + (failed > 0 ? ", \(failed) failed" : "")
            }
            title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.hasPrefix("Late LSP diagnostics") { return "Code check finished" }
            if title.hasSuffix(":") { title.removeLast() }
            if title.isEmpty { title = "Notice" }
        }
        guard let from, !from.isEmpty else { return title }
        return "\(title) · from \(from)"
    }
}
