import Foundation

/// What a finished hardware dictation asks for, before agent names are resolved.
public enum VoiceCommand: Equatable, Sendable {
    /// Plain dictation: the text stays in the composer.
    case dictation(String)
    /// Dictation that ended with "press enter": send `message` (the text before the phrase) to the
    /// active agent. May be empty ("press enter" alone), which must never produce an empty send.
    case submit(String)
    /// "open <agent>": switch to that agent.
    case open(agentQuery: String)
    /// "tell <agent> <message> [press enter]": switch to the agent and put `message` in its
    /// composer, sending it only when `submit` is true.
    case tell(agentQuery: String, message: String, submit: Bool)
    /// "cancel" / "clear" on its own: discard the dictation, nothing is sent.
    case cancel
}

/// Turns a transcript into ``VoiceCommand`` interpretations.
///
/// Commands are recognised only at the start of the utterance (after filler such as "okay",
/// "hey", "please"), except the send trigger, which is the exact trailing phrase "press enter"
/// (case and punctuation insensitive). "send" and "hit enter" deliberately do not submit: the
/// owner chose "press enter" so ordinary speech never sends by accident.
public enum VoiceCommandParser {
    /// Longest agent name, in spoken words, a command may carry.
    public static let maxAgentWords = 4

    static let leadingFiller: Set<String> = [
        "please", "hey", "hi", "okay", "ok", "um", "uh", "er", "erm", "so", "alright", "now",
    ]
    static let leadingFillerPairs: Set<[String]> = [["can", "you"], ["could", "you"], ["would", "you"]]
    static let cancelPhrases: Set<[String]> = [
        ["cancel"], ["clear"], ["cancel", "that"], ["clear", "that"], ["cancel", "it"], ["clear", "it"],
        ["never", "mind"], ["nevermind"],
    ]
    static let openVerbs: Set<String> = ["open", "show"]
    static let openVerbsWithTo: Set<String> = ["go", "switch", "jump"]
    static let tellVerbs: Set<String> = ["tell", "ask", "message"]
    static let splitMarkers: Set<String> = ["to", "that"]

    /// The primary interpretation.
    public static func parse(_ transcript: String) -> VoiceCommand {
        interpretations(transcript).first ?? .dictation("")
    }

    /// Every plausible interpretation, best first. A "tell" without a "to" can split its words
    /// between name and message several ways; the resolver scores each split against the roster.
    /// Never empty.
    public static func interpretations(_ transcript: String) -> [VoiceCommand] {
        readings(transcript).map(\.command)
    }

    /// One interpretation, and whether a "to"/"that" marker drew its name/message boundary.
    struct Reading {
        let command: VoiceCommand
        let marked: Bool
    }

    /// ``interpretations(_:)`` with each split's marker flag, for the resolver's ranking.
    static func readings(_ transcript: String) -> [Reading] {
        let all = tokens(transcript)
        let (spoken, submit) = strippingSubmitPhrase(all)
        let fallback = Reading(command: submit ? .submit(text(spoken)) : .dictation(text(spoken)), marked: false)

        var core = spoken
        stripLeadingFiller(&core)
        while core.count > 1, core.last?.norm == "please" { core.removeLast() }
        // "cancel" wins even with a trailing "press enter": a cancel must never send anything.
        if cancelPhrases.contains(core.map(\.norm)) {
            return [Reading(command: .cancel, marked: false)]
        }
        guard let verb = core.first?.norm else { return [fallback] }

        if openVerbs.contains(verb) || (openVerbsWithTo.contains(verb) && core.count > 1 && core[1].norm == "to") {
            let query = Array(core.dropFirst(openVerbs.contains(verb) ? 1 : 2))
            guard (1...maxAgentWords).contains(query.count) else { return [fallback] }
            return [Reading(command: .open(agentQuery: text(query)), marked: false)]
        }

        if tellVerbs.contains(verb) {
            let rest = Array(core.dropFirst())
            let splits = tellSplits(rest)
            guard !splits.isEmpty else { return [fallback] }
            return splits.map {
                Reading(command: .tell(agentQuery: text($0.query), message: text($0.message), submit: submit),
                        marked: $0.marked)
            }
        }
        return [fallback]
    }

    // MARK: - Tokens

    struct Token: Equatable {
        let raw: String
        /// Lowercased letters and digits only.
        let norm: String
    }

    static func tokens(_ transcript: String) -> [Token] {
        transcript.split(whereSeparator: \.isWhitespace).compactMap { word in
            let raw = String(word)
            let norm = String(raw.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
                .map(Character.init))
            return norm.isEmpty ? nil : Token(raw: raw, norm: norm)
        }
    }

    /// The tokens as text, without separators dangling at either end ("jarvis," -> "jarvis").
    static func text(_ tokens: [Token]) -> String {
        let joined = tokens.map(\.raw).joined(separator: " ")
        let edges = CharacterSet(charactersIn: ",;:-–—").union(.whitespacesAndNewlines)
        return joined.trimmingCharacters(in: edges)
    }

    static func strippingSubmitPhrase(_ tokens: [Token]) -> ([Token], Bool) {
        guard tokens.count >= 2,
              tokens[tokens.count - 2].norm == "press",
              tokens[tokens.count - 1].norm == "enter"
        else { return (tokens, false) }
        return (Array(tokens.dropLast(2)), true)
    }

    private static func stripLeadingFiller(_ tokens: inout [Token]) {
        while tokens.count > 1 {
            if leadingFiller.contains(tokens[0].norm) {
                tokens.removeFirst()
            } else if tokens.count > 2, leadingFillerPairs.contains([tokens[0].norm, tokens[1].norm]) {
                tokens.removeFirst(2)
            } else {
                return
            }
        }
    }

    /// Name/message splits for the words after a tell verb: "to"/"that" markers first (shortest
    /// name first), then plain splits shortest name first. A split never leaves an empty message.
    static func tellSplits(_ rest: [Token]) -> [(query: [Token], message: [Token], marked: Bool)] {
        guard rest.count >= 2 else { return [] }
        var splits: [(query: [Token], message: [Token], marked: Bool)] = []
        let limit = min(maxAgentWords, rest.count - 1)
        for i in 1...limit where i + 1 < rest.count && splitMarkers.contains(rest[i].norm) {
            splits.append((Array(rest[..<i]), Array(rest[(i + 1)...]), true))
        }
        for k in 1...limit where !splitMarkers.contains(rest[k].norm) || k + 1 >= rest.count {
            splits.append((Array(rest[..<k]), Array(rest[k...]), false))
        }
        return splits.filter { !text($0.message).isEmpty && !text($0.query).isEmpty }
    }
}

/// What a resolved "open" or "tell" does once its agent is chosen.
public enum VoiceCommandIntent: Equatable, Hashable, Sendable {
    case open
    case tell(message: String, submit: Bool)
}

/// One candidate offered when a command's agent is ambiguous.
public struct VoiceCommandChoice: Equatable, Hashable, Sendable {
    public let match: AgentNameMatch
    public let intent: VoiceCommandIntent

    public init(match: AgentNameMatch, intent: VoiceCommandIntent) {
        self.match = match
        self.intent = intent
    }
}

/// A transcript resolved against the live agent list.
public enum VoiceCommandResolution: Equatable, Sendable {
    case dictation(String)
    case submit(String)
    case cancel
    case open(AgentNameMatch)
    case tell(AgentNameMatch, message: String, submit: Bool)
    /// Several agents fit equally well: ask, never guess.
    case ambiguous([VoiceCommandChoice])
    /// The utterance looked like a command but names no agent above threshold. It never falls
    /// back to the active composer: "tell me a joke press enter" must not send anything.
    case noAgent(query: String)
}

/// Combines ``VoiceCommandParser`` and ``AgentNameMatcher``.
public enum VoiceCommandResolver {
    public static func resolve(_ transcript: String, matcher: AgentNameMatcher) -> VoiceCommandResolution {
        var candidates: [Candidate] = []
        var firstQuery: String?
        for reading in VoiceCommandParser.readings(transcript) {
            let query: String
            let intent: VoiceCommandIntent
            switch reading.command {
            case .cancel: return .cancel
            case .dictation(let text): return .dictation(text)
            case .submit(let text): return .submit(text)
            case .open(let agentQuery):
                query = agentQuery
                intent = .open
            case .tell(let agentQuery, let message, let submit):
                query = agentQuery
                intent = .tell(message: message, submit: submit)
            }
            if firstQuery == nil { firstQuery = query }
            let matches: [AgentNameMatch]
            switch matcher.match(query) {
            case .match(let match): matches = [match]
            case .ambiguous(let close): matches = close
            case .none: continue
            }
            let nameWords = SpokenName(query).words.count
            let spokenWords = VoiceCommandParser.tokens(query).count
            for match in matches {
                candidates.append(Candidate(choice: VoiceCommandChoice(match: match, intent: intent),
                                            nameWords: nameWords, marked: reading.marked,
                                            spokenWords: spokenWords, order: candidates.count))
            }
        }

        let ranked = candidates.sorted(by: Candidate.ranksBefore)
        guard let top = ranked.first else {
            return .noAgent(query: firstQuery ?? "")
        }
        var seen: Set<String> = []
        let close = ranked
            .filter { $0.choice.match.score >= top.choice.match.score - AgentNameMatcher.ambiguityMargin }
            .map(\.choice)
            .filter { seen.insert($0.match.agent.id).inserted }
        if close.count > 1 {
            return .ambiguous(Array(close.prefix(AgentNameMatcher.maxCandidates)))
        }
        return apply(top.choice)
    }

    /// One agent a split names, with what ranks it against the other splits.
    private struct Candidate {
        let choice: VoiceCommandChoice
        /// Words of the name that count toward it ("jarvis terminal" is one: "terminal" is a
        /// trailing filler the matcher ignores).
        let nameWords: Int
        /// The speaker drew the boundary with "to"/"that".
        let marked: Bool
        /// Words the split took from the utterance for the name.
        let spokenWords: Int
        /// Position in the parser's order, which lists "to"/"that" splits first.
        let order: Int

        /// Best score first. For equal scores, the split whose name has more words that count
        /// names the agent fully ("tell agent two hello" is agent-2 with "hello", not "two
        /// hello"); then a "to"/"that" split, whose boundary the speaker said ("tell the jarvis
        /// agent to deploy" sends "deploy"); then, between plain splits, the one that took fewer
        /// words, so a filler the matcher ignores stays in the message ("tell jarvis terminal
        /// crashed" keeps "terminal crashed"); then the parser's order.
        static func ranksBefore(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
            if lhs.choice.match.score != rhs.choice.match.score { return lhs.choice.match.score > rhs.choice.match.score }
            if lhs.nameWords != rhs.nameWords { return lhs.nameWords > rhs.nameWords }
            if lhs.marked != rhs.marked { return lhs.marked }
            if lhs.spokenWords != rhs.spokenWords { return lhs.spokenWords < rhs.spokenWords }
            return lhs.order < rhs.order
        }
    }

    /// The resolution the one remaining candidate stands for.
    private static func apply(_ choice: VoiceCommandChoice) -> VoiceCommandResolution {
        switch choice.intent {
        case .open: return .open(choice.match)
        case .tell(let message, let submit): return .tell(choice.match, message: message, submit: submit)
        }
    }
}
