import Foundation

/// An agent a spoken command can name: its pane, the label it is known by, and any user aliases.
public struct VoiceAgent: Equatable, Hashable, Sendable {
    /// The pane the command acts on.
    public let id: String
    /// The agent's name as the roster shows it (`AgentInfo.name`, else its display label).
    public let name: String
    /// Extra spoken forms the user added in Settings › Voice for this agent.
    public let aliases: [String]

    public init(id: String, name: String, aliases: [String] = []) {
        self.id = id
        self.name = name
        self.aliases = aliases
    }

    /// Every form the matcher compares a spoken query against: the name, the bare name of a
    /// federated agent ("studio/jarvis" -> "jarvis"), then the user aliases.
    public var spokenForms: [String] {
        var forms = [name]
        if let slash = name.lastIndex(of: "/") {
            let bare = String(name[name.index(after: slash)...])
            if !bare.isEmpty { forms.append(bare) }
        }
        return forms + aliases
    }
}

/// One agent's best score against a spoken query.
public struct AgentNameMatch: Equatable, Hashable, Sendable {
    public let agent: VoiceAgent
    /// 0...1; 1 is an exact match after normalisation.
    public let score: Double
    /// The name or alias that produced `score`.
    public let matchedForm: String
    /// The spoken words that were matched.
    public let query: String

    public init(agent: VoiceAgent, score: Double, matchedForm: String, query: String) {
        self.agent = agent
        self.score = score
        self.matchedForm = matchedForm
        self.query = query
    }
}

/// Outcome of matching a spoken agent name against the live roster.
public enum AgentMatchResult: Equatable, Sendable {
    /// One agent clearly wins at or above ``AgentNameMatcher/acceptThreshold``.
    case match(AgentNameMatch)
    /// Two or more agents score within ``AgentNameMatcher/ambiguityMargin`` of each other: never act.
    case ambiguous([AgentNameMatch])
    /// Nothing reaches the threshold.
    case none
}

/// Deterministic spoken-name matcher for the live agent list.
///
/// Speech recognisers regularly misspell agent names ("Herder" for herdr, "Anio" for enyo,
/// "Fleet up" for fleetup, "l l m opt" for llm-opt). Each spoken form is normalised (case,
/// punctuation, hyphens/underscores/dots as spaces, number words as digits, spelled-out letters
/// merged, leading articles and trailing "agent"/"pane" dropped), then scored by edit distance on
/// the space-free form, boosted when a simple phonetic key agrees. Names of three letters or fewer
/// need an exact (or, at three letters, a sound) match so a short word never lands on an agent by accident.
public struct AgentNameMatcher: Sendable {
    /// Minimum score that may open or message an agent.
    public static let acceptThreshold = 0.78
    /// A runner-up this close to the best score (and itself above threshold) makes the result ambiguous.
    public static let ambiguityMargin = 0.08
    /// At most this many candidates are offered in an ambiguity picker.
    public static let maxCandidates = 4

    public let agents: [VoiceAgent]

    public init(agents: [VoiceAgent]) {
        self.agents = agents
    }

    /// Matches `query` against every agent and applies the threshold and ambiguity rules.
    public func match(_ query: String) -> AgentMatchResult {
        let spoken = SpokenName(query)
        guard !spoken.compact.isEmpty else { return .none }
        let ranked = agents
            .compactMap { best(for: $0, spoken: spoken) }
            .filter { $0.score >= Self.acceptThreshold }
            .sorted { lhs, rhs in
                lhs.score != rhs.score ? lhs.score > rhs.score : lhs.agent.name < rhs.agent.name
            }
        guard let top = ranked.first else { return .none }
        let close = ranked.filter { $0.score >= top.score - Self.ambiguityMargin }
        if close.count > 1 {
            return .ambiguous(Array(close.prefix(Self.maxCandidates)))
        }
        return .match(top)
    }

    /// The best score `agent` reaches for `query`, whatever the threshold (nil for an empty query).
    public func score(_ query: String, agent: VoiceAgent) -> AgentNameMatch? {
        let spoken = SpokenName(query)
        guard !spoken.compact.isEmpty else { return nil }
        return best(for: agent, spoken: spoken)
    }

    private func best(for agent: VoiceAgent, spoken: SpokenName) -> AgentNameMatch? {
        var winner: AgentNameMatch?
        for form in agent.spokenForms {
            let candidate = SpokenName(form)
            guard !candidate.compact.isEmpty else { continue }
            let value = Self.similarity(spoken, candidate)
            if value > (winner?.score ?? -1) {
                winner = AgentNameMatch(agent: agent, score: value, matchedForm: form, query: spoken.raw)
            }
        }
        return winner
    }

    /// Similarity of two normalised names, 0...1.
    static func similarity(_ a: SpokenName, _ b: SpokenName) -> Double {
        if a.compact == b.compact { return 1 }
        let longest = max(a.compact.count, b.compact.count)
        let distance = editDistance(a.compact, b.compact)
        let editScore = 1 - Double(distance) / Double(longest)
        // Short names must match exactly: "me" is not "mel", "ui" is not "ux". A three-letter
        // name may still match by sound ("Aggie" for agy), never by spelling alone.
        let shortest = min(a.compact.count, b.compact.count)
        guard shortest > 3 else {
            guard shortest == 3, min(a.phonetic.count, b.phonetic.count) >= 2 else { return 0 }
            return phoneticBoost(a, b, editScore: editScore) ?? 0
        }
        guard distance <= maxEdits(forLength: shortest) else {
            return phoneticBoost(a, b, editScore: editScore) ?? 0
        }
        return max(editScore, phoneticBoost(a, b, editScore: editScore) ?? 0)
    }

    /// A phonetic agreement lifts an edit score that spelling alone leaves low ("Phobos"/"fobos",
    /// "Anio"/"enyo"). Short keys collide easily, so they also need some spelling overlap.
    private static func phoneticBoost(_ a: SpokenName, _ b: SpokenName, editScore: Double) -> Double? {
        guard a.phonetic == b.phonetic, !a.phonetic.isEmpty else { return nil }
        if a.phonetic.count < 3 && editScore < 0.4 { return nil }
        return 0.8 + 0.15 * editScore
    }

    private static func maxEdits(forLength length: Int) -> Int {
        switch length {
        case ...3: return 0
        case 4...5: return 1
        case 6...8: return 2
        default: return 3
        }
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

/// A spoken or written agent name reduced to comparable forms.
struct SpokenName: Equatable {
    /// The text as given.
    let raw: String
    /// Normalised words ("herdr app", "llm opt", "agent 2").
    let words: [String]
    /// The words joined without spaces: the form edit distance runs on.
    let compact: String
    /// A coarse sound key of `compact`.
    let phonetic: String

    init(_ raw: String) {
        self.raw = raw
        words = Self.normalisedWords(raw)
        compact = words.joined()
        phonetic = Self.phoneticKey(compact)
    }

    private static let leadingDrops: Set<String> = ["the", "a", "an", "my", "our", "to"]
    private static let trailingDrops: Set<String> = ["agent", "pane", "terminal", "chat", "please", "now"]
    static let numberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5",
        "six": "6", "seven": "7", "eight": "8", "nine": "9", "ten": "10", "eleven": "11",
        "twelve": "12", "thirteen": "13", "fourteen": "14", "fifteen": "15", "sixteen": "16",
        "seventeen": "17", "eighteen": "18", "nineteen": "19", "twenty": "20",
        "first": "1", "second": "2", "third": "3",
    ]

    static func normalisedWords(_ raw: String) -> [String] {
        let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
        var cleaned = ""
        cleaned.reserveCapacity(folded.count)
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                cleaned.unicodeScalars.append(scalar)
            } else if scalar == "'" || scalar == "\u{2019}" {
                continue   // "jarvis's" -> "jarviss", not two words
            } else {
                cleaned.append(" ")
            }
        }
        let tokens = cleaned.split(separator: " ").map { word -> String in
            let token = String(word)
            return numberWords[token] ?? token
        }
        // Merge spelled letters first, so the "a" of "a g y" is a letter, not an article.
        var words = mergeSpelledLetters(tokens)
        while words.count > 1, let first = words.first, leadingDrops.contains(first) { words.removeFirst() }
        while words.count > 1, let last = words.last, trailingDrops.contains(last) { words.removeLast() }
        return words
    }

    /// "l l m opt" -> "llm opt": runs of single letters spelled out by the recogniser become one word.
    private static func mergeSpelledLetters(_ words: [String]) -> [String] {
        var merged: [String] = []
        var run = ""
        for word in words {
            if word.count == 1, word.first?.isLetter == true {
                run += word
            } else {
                if !run.isEmpty { merged.append(run); run = "" }
                merged.append(word)
            }
        }
        if !run.isEmpty { merged.append(run) }
        return merged
    }

    /// A small Metaphone-like key: similar-sounding spellings collapse together, vowels after the
    /// first sound drop, repeats fold. Deterministic and ASCII-only; digits pass through.
    static func phoneticKey(_ compact: String) -> String {
        guard !compact.isEmpty else { return "" }
        var s = compact
        let replacements: [(String, String)] = [
            ("ph", "f"), ("ck", "k"), ("sch", "sk"), ("sh", "x"), ("ch", "x"), ("th", "t"),
            ("qu", "kw"), ("q", "k"), ("x", "ks"), ("z", "s"), ("dg", "j"), ("gh", "g"),
            ("wr", "r"), ("kn", "n"), ("y", "i"), ("w", "u"),
        ]
        for (from, to) in replacements { s = s.replacingOccurrences(of: from, with: to) }
        let chars = Array(s)
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        var key = ""
        var last: Character?
        for (index, char) in chars.enumerated() {
            var mapped = char
            if char == "c" {
                let next = index + 1 < chars.count ? chars[index + 1] : nil
                mapped = (next == "e" || next == "i") ? "s" : "k"
            }
            if vowels.contains(mapped) {
                // Only a leading vowel counts, and every leading vowel is the same sound.
                if index == 0 { mapped = "a" } else { last = nil; continue }
            }
            if mapped == last { continue }
            key.append(mapped)
            last = mapped
        }
        return key
    }
}
