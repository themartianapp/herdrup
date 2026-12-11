import Foundation

/// `@name` tagging in the Gram composer: typing `@` lists the agents, picking one puts
/// `@name ` into the text, and sending resolves the first known mention to the post's `to`.
/// A message with no known mention goes to the shared queue.
///
/// The rules, kept deliberately small:
/// - A mention starts with `@` at the start of the text or after whitespace (a space or a
///   newline), so `me@vetrina.dev` is never one.
/// - A known mention matches a bare agent name case-insensitively and ends at the end of
///   the text or at a character that cannot continue a name: `@vetrina,` and `@vetrina.`
///   are mentions, `@vetrina2`, `@vetrina-ops` and `@vetrina.dev` are not. Names may hold
///   `-`, `_` and `.` (`trend-scout`, `ci-watch`). Because a name must end the token, two
///   such names never both match at one `@`: where the shorter ends, the longer goes on
///   with a letter, digit, `-`, `_` or a `.` before one, none of which ends a name.
/// - Only the first known mention addresses the post. A leading one (nothing but whitespace
///   before it) is the address, so it and the run of whitespace and separating punctuation
///   after it (`, ` `: ` ` - `) leave the body; a mention later in the text is part of the
///   message and stays.
public enum GramMention {
    /// The `@token` being typed: the run before `cursor` (the end of the text when nil) back
    /// to an `@` at the start of the text or after whitespace. `query` is the token without
    /// the `@` up to `cursor` (empty right after typing `@`); `range` covers the `@` and the
    /// name through any part of it after `cursor`, to where a name ends (`endsName`), so a
    /// completion replaces the whole name and keeps what follows it (`@sc|out, go`).
    /// Nil when the run holds no such `@`, so `me@host` and `a b` have no query.
    public static func activeQuery(
        in text: String, cursor: String.Index? = nil
    ) -> (range: Range<String.Index>, query: String)? {
        let end = cursor ?? text.endIndex
        var index = end
        while index > text.startIndex {
            let previous = text.index(before: index)
            let character = text[previous]
            if character.isWhitespace { return nil }
            if character == "@" {
                guard previous == text.startIndex || text[text.index(before: previous)].isWhitespace else {
                    return nil
                }
                var nameEnd = end
                while !endsName(text, at: nameEnd) {
                    nameEnd = text.index(after: nameEnd)
                }
                return (previous..<nameEnd, String(text[text.index(after: previous)..<end]))
            }
            index = previous
        }
        return nil
    }

    /// `text` with `range` (an `activeQuery` range) replaced by `@name` and a space, keeping
    /// the text before and after it as it was: a space right after the range is the one the
    /// completion ends with, and punctuation right after it (`@name, go`) gets none.
    public static func complete(
        _ text: String, replacing range: Range<String.Index>, with name: String
    ) -> String {
        completion(text, replacing: range, with: name).text
    }

    /// `complete`, with where the caret belongs: right after `@name` and its space, counted
    /// in UTF-16 units from the end of the text (as the composer keeps its caret).
    public static func completion(
        _ text: String, replacing range: Range<String.Index>, with name: String
    ) -> (text: String, caretFromEnd: Int) {
        let before = String(text[..<range.lowerBound]) + "@" + name
        let rest = String(text[range.upperBound...])
        guard let next = rest.first else { return (before + " ", 0) }
        if next == " " { return (before + rest, rest.utf16.count - 1) }
        if next.isWhitespace { return (before + " " + rest, rest.utf16.count) }
        return (before + rest, rest.utf16.count)
    }

    /// Who a composed message goes to and what it says. The first known mention gives the
    /// recipient, spelled as in `knownNames`; a leading one is stripped from the body with the
    /// space and at most ONE separator after it on the same line (and any whitespace before
    /// it). No known mention: the recipient is nil (the shared queue) and `text` unchanged.
    public static func resolve(
        _ text: String, knownNames: [String]
    ) -> (recipient: String?, body: String) {
        guard let first = mentions(in: text, knownNames: knownNames).first else { return (nil, text) }
        guard text[..<first.range.lowerBound].allSatisfy(\.isWhitespace) else {
            return (first.name, text)
        }
        var bodyStart = first.range.upperBound
        func skip(while keep: (Character) -> Bool) {
            while bodyStart < text.endIndex, keep(text[bodyStart]) { bodyStart = text.index(after: bodyStart) }
        }
        skip { $0.isWhitespace && !$0.isNewline }
        // A separator only on the mention's own line: on the next line it is the message's
        // ("@vetrina\n- item one" keeps its bullet).
        if bodyStart < text.endIndex, !text[bodyStart].isNewline, isSeparator(at: bodyStart, in: text) {
            bodyStart = text.index(after: bodyStart)
        }
        skip(while: \.isWhitespace)
        return (first.name, String(text[bodyStart...]))
    }

    /// The draft re-addressed to `name` (the pill sheet's "Write to"): `@name ` at the start,
    /// in place of a leading addressing mention and what separated it from the message, or
    /// of a leading `@token` naming no one. A mention later in the text is the message's and
    /// stays.
    public static func addressing(_ text: String, to name: String, knownNames: [String]) -> String {
        let resolved = resolve(text, knownNames: knownNames)
        var rest = text
        if resolved.recipient != nil, resolved.body != text {
            rest = resolved.body
        } else if let token = leadingToken(in: text) {
            rest = dropping(leadingToken: token, from: text)
        }
        return "@" + name + " " + rest
    }

    /// The draft sent to the shared queue instead (the pill sheet's "Shared queue"): every
    /// mention that would address it is taken off, wherever it is, with one space next to
    /// it, and so is a leading `@token` naming no one.
    public static func unaddressed(_ text: String, knownNames: [String]) -> String {
        var text = text
        for _ in 0...ranges(in: text, knownNames: knownNames).count {
            let resolved = resolve(text, knownNames: knownNames)
            guard resolved.recipient != nil else { break }
            if resolved.body != text {
                text = resolved.body
            } else if let range = ranges(in: text, knownNames: knownNames).first {
                text = removing(range, from: text)
            }
        }
        if let token = leadingToken(in: text) {
            text = dropping(leadingToken: token, from: text)
        }
        return text
    }

    /// `text` without its leading `@token` and the whitespace around it.
    private static func dropping(leadingToken token: String, from text: String) -> String {
        String(text.drop(while: \.isWhitespace).dropFirst(1 + token.count).drop(while: \.isWhitespace))
    }

    /// `text` without the mention at `range` and one space next to it ("ship it @vetrina" ->
    /// "ship it", "ask @vetrina to ship" -> "ask to ship").
    private static func removing(_ range: Range<String.Index>, from text: String) -> String {
        var lower = range.lowerBound
        var upper = range.upperBound
        if lower > text.startIndex, text[text.index(before: lower)] == " " {
            lower = text.index(before: lower)
        } else if upper < text.endIndex, text[upper] == " " {
            upper = text.index(after: upper)
        }
        var result = text
        result.removeSubrange(lower..<upper)
        return result
    }

    /// What may sit between a leading mention and the message: "@vetrina, ship it",
    /// "@vetrina: go", "@vetrina;go", "@vetrina - go". A dash counts only when a space (or
    /// nothing) follows it, so the message's own "-v", "--dry-run" or "-5%" stays; a comma,
    /// colon or semicolon only before a space, letter or digit, so ":)" stays.
    private static func isSeparator(at index: String.Index, in text: String) -> Bool {
        let next = text.index(after: index) < text.endIndex ? text[text.index(after: index)] : nil
        switch text[index] {
        case "-", "–", "—":
            return next.map(\.isWhitespace) ?? true
        case ",", ":", ";":
            return next.map { $0.isWhitespace || $0.isLetter || $0.isNumber } ?? true
        default:
            return false
        }
    }

    /// The token after a LEADING `@` (nothing but whitespace before it), up to where a name
    /// may end: "vetrna" for "@vetrna hi", "" for "@ hi" or "@". Nil when the text does not
    /// start with `@`. Lets the composer tell a leading `@name` that names no agent (and so
    /// must not silently go to the shared queue) from plain text.
    public static func leadingToken(in text: String) -> String? {
        guard let at = text.firstIndex(where: { !$0.isWhitespace }), text[at] == "@" else { return nil }
        let nameStart = text.index(after: at)
        var index = nameStart
        while index < text.endIndex, !endsName(text, at: index) {
            index = text.index(after: index)
        }
        return String(text[nameStart..<index])
    }

    /// Bare agent names an `@` can address, deduplicated case-insensitively while keeping
    /// the first spelling seen. Shared by draft classification (`GramDraftAddress.classify`)
    /// and composer addressing commands (`addressing` / `unaddressed`) so they cannot drift.
    public static func knownNames(for agents: [GramRecipient]) -> [String] {
        var seen = Set<String>()
        return agents.compactMap { agent in
            seen.insert(agent.name.lowercased()).inserted ? agent.name : nil
        }
    }

    /// The ranges of every known mention in `text` (each from its `@` to the end of the
    /// name), in order. The composer draws the addressing one in the brand colour.
    public static func ranges(in text: String, knownNames: [String]) -> [Range<String.Index>] {
        mentions(in: text, knownNames: knownNames).map(\.range)
    }

    private static func mentions(
        in text: String, knownNames: [String]
    ) -> [(range: Range<String.Index>, name: String)] {
        let names = knownNames.filter { !$0.isEmpty }
        guard !names.isEmpty else { return [] }
        var found: [(range: Range<String.Index>, name: String)] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "@",
                  index == text.startIndex || text[text.index(before: index)].isWhitespace else {
                index = text.index(after: index)
                continue
            }
            let mentionStart = index
            let nameStart = text.index(after: mentionStart)
            index = nameStart
            for name in names {
                guard let nameEnd = text.index(nameStart, offsetBy: name.count, limitedBy: text.endIndex),
                      String(text[nameStart..<nameEnd]).caseInsensitiveCompare(name) == .orderedSame,
                      endsName(text, at: nameEnd) else { continue }
                found.append((mentionStart..<nameEnd, name))
                index = nameEnd
                break
            }
        }
        return found
    }

    /// Whether a name may end at `index`: the end of the text, or a character that cannot
    /// continue one. A `.` ends a name only when no letter or digit follows it, so the full
    /// stop in `@vetrina.` does and the domain in `@vetrina.dev` does not.
    private static func endsName(_ text: String, at index: String.Index) -> Bool {
        guard index < text.endIndex else { return true }
        let next = text[index]
        if next == "." {
            let after = text.index(after: index)
            return after == text.endIndex || !continuesName(text[after])
        }
        return !continuesName(next)
    }

    private static func continuesName(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_"
    }
}

/// Where a composed Gram draft is addressed.
public enum GramDraftRoute: Equatable, Sendable {
    /// No explicit mention: the shared queue (or a preserved attachment retry route, if active).
    case queue
    /// One agent, by its exact sender ID.
    case agent(GramRecipient)
    /// A typed name several agents share and none was picked for.
    case ambiguous(String)
    /// A leading `@token` that names no agent in Gram (`""` for a bare `@`).
    case unknown(String)
}

/// The resolved destination, stripped message body, highlight range, and retained
/// exact-agent pick for a Gram draft.
///
/// Shared between Send, composer UI hints, picker sync, and `GramAttachmentRouteState` so
/// draft-edit route reconciliation and Send always agree on destination classification.
public struct GramDraftAddress: Equatable, Sendable {
    public let route: GramDraftRoute
    /// What is posted: the text with a leading addressing mention taken off.
    public let body: String
    /// The addressing mention's range in the draft, drawn in the brand colour; nil unless
    /// the route is one agent.
    public let accent: Range<String.Index>?
    /// The picked exact agent to keep attached across edits: preserved while the draft's
    /// first known `@mention` still names `pickedAgent` (even if a separate leading `@token`
    /// temporarily makes `route` `.unknown`), and cleared once that mention is gone or
    /// replaced by a different known agent.
    public let retainedPickedAgent: GramRecipient?

    /// Classifies where `draft` goes and what it says (`GramMention.resolve`).
    ///
    /// The first known mention addresses the draft: `pickedAgent` when it matches that name,
    /// otherwise the single agent with that bare name; a name shared by multiple agents with no
    /// pick is `.ambiguous`. A leading `@token` that does not resolve as the leading mention is
    /// always `.unknown` so it never quietly falls through to the shared queue or a later
    /// mention. No mention at all yields `.queue`.
    public static func classify(
        _ draft: String,
        agents: [GramRecipient],
        pickedAgent: GramRecipient? = nil
    ) -> GramDraftAddress {
        let names = GramMention.knownNames(for: agents)
        let resolved = GramMention.resolve(draft, knownNames: names)
        let isLeading = resolved.recipient != nil && resolved.body != draft
        let retainedPick: GramRecipient? = {
            guard let picked = pickedAgent,
                  let name = resolved.recipient,
                  picked.name.caseInsensitiveCompare(name) == .orderedSame else {
                return nil
            }
            return picked
        }()
        if let token = GramMention.leadingToken(in: draft), !isLeading {
            return GramDraftAddress(
                route: .unknown(token),
                body: resolved.body,
                accent: nil,
                retainedPickedAgent: retainedPick
            )
        }
        guard let name = resolved.recipient else {
            return GramDraftAddress(
                route: .queue,
                body: resolved.body,
                accent: nil,
                retainedPickedAgent: nil
            )
        }
        let route: GramDraftRoute
        if let picked = retainedPick {
            route = .agent(picked)
        } else {
            let named = agents.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            route = named.count == 1 ? .agent(named[0]) : .ambiguous(name)
        }
        var accent: Range<String.Index>?
        if case .agent = route { accent = GramMention.ranges(in: draft, knownNames: names).first }
        return GramDraftAddress(
            route: route,
            body: resolved.body,
            accent: accent,
            retainedPickedAgent: retainedPick
        )
    }
}
