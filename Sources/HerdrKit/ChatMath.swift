import Foundation

/// A TeX formula found in a chat reply's inline text (`ChatMath.segments`).
public struct ChatMathSpan: Hashable, Sendable {
    /// The LaTeX between the delimiters, trimmed.
    public let source: String
    /// `$$…$$` or `\[…\]` (display style); `$…$` or `\(…\)` are inline (text style).
    public let display: Bool
    /// The span exactly as written, delimiters included: what shows when the formula does
    /// not parse, and what Copy writes.
    public let raw: String

    public init(source: String, display: Bool, raw: String) {
        self.source = source
        self.display = display
        self.raw = raw
    }
}

public enum ChatMathSegment: Hashable, Sendable {
    case text(String)
    case math(ChatMathSpan)

    /// The segment as written: joined in order, a text's segments are the text again.
    public var raw: String {
        switch self {
        case .text(let text): text
        case .math(let span): span.raw
        }
    }
}

/// Where the formulas are in a reply's text, for the Chat view to draw them. Pure, so the
/// rules live here, where they are unit-tested on Linux; the app draws what this finds.
///
/// Delimiters: `$…$` and `\(…\)` inline, `$$…$$` and `\[…\]` display. A single `$` follows
/// pandoc's rule, so prices and shell variables stay prose: the opening `$` is not followed
/// by whitespace, and the first unescaped `$` after it closes the formula only when it is
/// not preceded by whitespace, not followed by a digit, a capital letter A–Z or `{`, and,
/// when followed by `[a-z_]`, only after formula-like TeX (`closesBeforeLowercase`). These
/// guards beyond pandoc match the desktop chat, so `$HOME/bin:$PATH`, `$dir/$file` and JSON
/// `"$ref"` keys stay prose; otherwise the opening `$` is a literal dollar ("$5 and $10",
/// "costs $3.50", "$HOME and $PATH"). `$n$th` and `$x$-axis` still close. `\$` is always a
/// literal dollar. Inside a paragraph, `\(…\)` and `\[…\]` hold a formula only when the content
/// looks like TeX (`bracketHoldsFormula`): markdown escapes its brackets the same way, so
/// `\[1\]`, `\[WIP\]` and `\(optional\)` stay prose, while `\(x\)` and `\(n - 1\)` are math.
/// A formula never contains a code span and never crosses a blank line:
/// one that would is not a formula, so code stays untouched. Only CLOSED delimiters make a
/// formula, so a reply still streaming its formula shows the text as it arrives instead of
/// turning the rest of the paragraph into math.
public enum ChatMath {
    /// Stands for one formula in `protected(_:)`'s text: a private-use scalar, so the
    /// markdown parser leaves it as one character and no LaTeX reaches it.
    public static let placeholder: Character = "\u{E000}"

    /// The source as the native typesetter (SwiftMath) should see it. `8{,}760` is TeX's
    /// idiom for a thousands comma without the punctuation space, which SwiftMath ignores
    /// (it draws "8, 760"); `\mathord{,}` makes the comma an ordinary atom, so the digits
    /// stay together. The source the reader copies or hears is unchanged.
    public static func typesetSource(_ source: String) -> String {
        source.replacingOccurrences(of: "{,}", with: "\\mathord{,}")
    }

    /// The font size that draws an inline formula, measured `width` points wide at `size`, no
    /// wider than `maxWidth`, the width of the text it sits in: `size` when it fits, otherwise
    /// scaled down in proportion (a formula's width follows its font size), rounded down to a
    /// quarter point. An inline formula is an image inside a wrapping `Text`, which can neither
    /// wrap nor scroll it, so one wider than its column or table cell would be cut off. Never
    /// below `minimum`: a table cell passes `minimumInlineFontSize`, since its table widens its
    /// columns for a formula still wider and scrolls; a paragraph cannot, so it passes none.
    public static func inlineFontSize(_ size: Double, width: Double, maxWidth: Double, minimum: Double = 0) -> Double {
        guard width > maxWidth, maxWidth > 0 else { return size }
        return max(minimum, (size * maxWidth / width * 4).rounded(.down) / 4)
    }

    /// The smallest readable size for a formula in text of `size` points, where the text can
    /// scroll instead (a table cell): 70% of it, rounded up to a quarter point.
    public static func minimumInlineFontSize(_ size: Double) -> Double {
        (size * 0.7 * 4).rounded(.up) / 4
    }

    /// The text cut into prose and formulas, in order; `segments.map(\.raw).joined()` is the
    /// text again. Text without a formula is one `.text` (none when empty).
    public static func segments(_ text: String) -> [ChatMathSegment] {
        guard mayContainMath(text) else { return text.isEmpty ? [] : [.text(text)] }
        var scanner = Scanner(text)
        return scanner.run()
    }

    /// Whether the text holds at least one formula.
    public static func containsMath(_ text: String) -> Bool {
        segments(text).contains { if case .math = $0 { true } else { false } }
    }

    /// The text with every formula replaced by one `placeholder`, and the formulas in the
    /// same order; nil when there is none. A `placeholder` already in the prose becomes
    /// U+FFFD, so each one left stands for exactly one formula.
    public static func protected(_ text: String) -> (text: String, spans: [ChatMathSpan])? {
        let segments = segments(text)
        var spans: [ChatMathSpan] = []
        var out = ""
        for segment in segments {
            switch segment {
            case .text(let prose):
                out += prose.contains(placeholder)
                    ? prose.replacingOccurrences(of: String(placeholder), with: "\u{FFFD}") : prose
            case .math(let span):
                out.append(placeholder)
                spans.append(span)
            }
        }
        return spans.isEmpty ? nil : (out, spans)
    }

    /// The display formula opening at `lines[start]`: `$$` or `\[` first on the line, closed
    /// by `$$` or `\]` at the end of that line or a later one, with no blank line between.
    /// Its LaTeX, and the index of the line after it. nil when the formula is not closed yet
    /// (a reply still streaming), is empty, or text follows the closing delimiter: those stay
    /// paragraph text.
    public static func displayBlock(_ lines: [String], at start: Int) -> (source: String, next: Int)? {
        guard start < lines.count else { return nil }
        let first = lines[start].trimmingCharacters(in: .whitespaces)
        let open: String
        let close: String
        if first.hasPrefix("$$") {
            (open, close) = ("$$", "$$")
        } else if first.hasPrefix("\\[") {
            (open, close) = ("\\[", "\\]")
        } else {
            return nil
        }
        var body: [Substring] = []
        var line = first.dropFirst(open.count)
        var index = start
        while true {
            if let range = line.range(of: close) {
                guard line[range.upperBound...].allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
                body.append(line[..<range.lowerBound])
                let source = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return source.isEmpty ? nil : (source, index + 1)
            }
            body.append(line)
            index += 1
            guard index < lines.count else { return nil }
            line = Substring(lines[index])
            if line.allSatisfy({ $0 == " " || $0 == "\t" }) { return nil }
        }
    }

    /// No `$` and no backslash: nothing to scan (most text), without allocating.
    private static func mayContainMath(_ text: String) -> Bool {
        text.utf8.contains { $0 == 0x24 || $0 == 0x5C }
    }

    private struct Scanner {
        let s: [Unicode.Scalar]
        var segments: [ChatMathSegment] = []
        var textStart = 0
        /// Backtick run lengths with no closing run left after where they were last looked
        /// for: later searches cannot find one either, so long text stays linear.
        var unclosedRuns = Set<Int>()
        /// Closing delimiters (`$$`, `\)`, `\]`) already searched for to the end of the text.
        var missingClosers = Set<Unicode.Scalar>()

        init(_ text: String) { s = Array(text.unicodeScalars) }

        mutating func run() -> [ChatMathSegment] {
            let n = s.count
            var i = 0
            while i < n {
                switch s[i] {
                case "`":
                    i = codeSpanEnd(i) ?? runEnd(i)
                case "\\":
                    guard i + 1 < n else { i += 1; continue }
                    let next = s[i + 1]
                    if next == "(" || next == "[",
                       let end = bracketClose(from: i + 2, closer: next == "(" ? ")" : "]"),
                       bracketHoldsFormula((i + 2)..<end, display: next == "[") {
                        emit(open: i, contentStart: i + 2, contentEnd: end, end: end + 2, display: next == "[")
                        i = end + 2
                    } else {
                        // An escape: `\$` is a dollar, `\\` a backslash, `\`` a backtick.
                        i += 2
                    }
                case "$":
                    if i + 1 < n, s[i + 1] == "$" {
                        if let end = doubleDollarClose(from: i + 2) {
                            emit(open: i, contentStart: i + 2, contentEnd: end, end: end + 2, display: true)
                            i = end + 2
                        } else {
                            i += 2
                        }
                    } else if let end = singleDollarClose(open: i) {
                        emit(open: i, contentStart: i + 1, contentEnd: end, end: end + 1, display: false)
                        i = end + 1
                    } else {
                        i += 1
                    }
                default:
                    i += 1
                }
            }
            if textStart < n { segments.append(.text(string(textStart..<n))) }
            return segments
        }

        /// Records a formula unless its content is blank, which stays text.
        mutating func emit(open: Int, contentStart: Int, contentEnd: Int, end: Int, display: Bool) {
            let source = string(contentStart..<contentEnd).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty else { return }
            if textStart < open { segments.append(.text(string(textStart..<open))) }
            segments.append(.math(ChatMathSpan(source: source, display: display, raw: string(open..<end))))
            textStart = end
        }

        /// Whether the content of an inline `\(…\)` or `\[…\]` is TeX rather than prose between
        /// markdown-escaped brackets or parentheses. Anything other than ASCII letters, digits,
        /// whitespace and sentence punctuation (an operator, a brace, a TeX command, a non-ASCII
        /// symbol) makes it TeX. Without one, `\[…\]` is prose (`\[x\]`, `\[OK\]`, `\[v2\]`,
        /// `\[TL;DR\]`). `\(…\)` is TeX for a short variable (`\(x\)`, `\(2n\)`, `\(xy\)`,
        /// `\(n!\)`, `\(i, j\)`) and prose when clearly prose: no letter (`\(2\)`), a word of three
        /// or more letters (`\(optional\)`), or an abbreviation, a period after a letter
        /// (`\(e.g.\)`, `\(cf.\)`, `\(p. 4\)`, `\(v.2\)`). The one exception is a sentence period:
        /// the last character, after a single letter, it stays TeX (`\(x.\)`, `\(a, b.\)`).
        func bracketHoldsFormula(_ content: Range<Int>, display: Bool) -> Bool {
            let last = content.last { !isWhitespace(s[$0]) }
            var letters = 0
            var run = 0
            var prose = false
            for k in content {
                let c = s[k]
                if isLetter(c) {
                    letters += 1
                    run += 1
                    if run >= 3 { prose = true }
                    continue
                }
                if c == ".", run > 0, !(run == 1 && k == last) { prose = true }
                run = 0
                if isWhitespace(c) || isDigit(c) || Self.sentencePunctuation.contains(c) { continue }
                return true
            }
            return !display && letters > 0 && !prose
        }

        static let sentencePunctuation: Set<Unicode.Scalar> = [".", ",", ";", ":", "!", "?", "'", "\""]

        /// The closing `$` of a `$` at `open`, by pandoc's rule (see `ChatMath`).
        mutating func singleDollarClose(open: Int) -> Int? {
            let n = s.count
            guard open + 1 < n, !isWhitespace(s[open + 1]) else { return nil }
            var j = open + 1
            while j < n {
                switch s[j] {
                case "\\":
                    j += 2
                case "`":
                    if codeSpanEnd(j) != nil { return nil }
                    j = runEnd(j)
                case "\n":
                    if blankLineFollows(j) { return nil }
                    j += 1
                case "$":
                    if isWhitespace(s[j - 1]) { return nil }
                    if j + 1 < n {
                        let next = s[j + 1]
                        if isDigit(next) || isCapital(next) || next == "{" { return nil }
                        if isLower(next) || next == "_", !closesBeforeLowercase(open: open, close: j) {
                            return nil
                        }
                    }
                    return j
                default:
                    j += 1
                }
            }
            return nil
        }

        /// A `$` directly followed by `[a-z_]` closes only a formula-like TeX, so
        /// `$dir/$file`, JSON `"$ref"` keys and `$foo$bar` stay prose while `$n$th`,
        /// `$x$-axis`, `$\alpha$s` and the plurals `$x_i$s`, `$x^2$s` still close (the desktop
        /// chat's rule): the TeX ends in `[A-Za-z})\]]` or a one-character sub- or superscript
        /// (`[_^][A-Za-z0-9]`), has no whitespace, does not start with a digit, and is not a
        /// bare identifier of two or more `[A-Za-z0-9_]` unless it is exactly
        /// `[A-Za-z]_[A-Za-z0-9]`.
        func closesBeforeLowercase(open: Int, close: Int) -> Bool {
            let tex = (open + 1)..<close
            guard let first = tex.first, !isDigit(s[first]) else { return false }
            let last = s[close - 1]
            let endsLikeFormula = isLetter(last) || last == "}" || last == ")" || last == "]"
            let endsInScript = tex.count >= 2 && (s[close - 2] == "_" || s[close - 2] == "^")
                && (isLetter(last) || isDigit(last))
            guard endsLikeFormula || endsInScript else { return false }
            var identifier = true
            for k in tex {
                let c = s[k]
                if isWhitespace(c) { return false }
                if !(isLetter(c) || isDigit(c) || c == "_") { identifier = false }
            }
            guard identifier, tex.count >= 2 else { return true }
            return tex.count == 3 && isLetter(s[first]) && s[first + 1] == "_" && (isLetter(last) || isDigit(last))
        }

        /// The index of the closing `$$` searched from `from`.
        mutating func doubleDollarClose(from: Int) -> Int? {
            guard !missingClosers.contains("$") else { return nil }
            let n = s.count
            var j = from
            while j < n {
                switch s[j] {
                case "\\":
                    j += 2
                case "`":
                    if codeSpanEnd(j) != nil { return nil }
                    j = runEnd(j)
                case "\n":
                    if blankLineFollows(j) { return nil }
                    j += 1
                case "$":
                    if j + 1 < n, s[j + 1] == "$" { return j }
                    j += 1
                default:
                    j += 1
                }
            }
            missingClosers.insert("$")
            return nil
        }

        /// The index of the backslash of the closing `\)` or `\]` searched from `from`.
        mutating func bracketClose(from: Int, closer: Unicode.Scalar) -> Int? {
            guard !missingClosers.contains(closer) else { return nil }
            let n = s.count
            var j = from
            while j < n {
                switch s[j] {
                case "\\":
                    if j + 1 < n, s[j + 1] == closer { return j }
                    j += 2
                case "`":
                    if codeSpanEnd(j) != nil { return nil }
                    j = runEnd(j)
                case "\n":
                    if blankLineFollows(j) { return nil }
                    j += 1
                default:
                    j += 1
                }
            }
            missingClosers.insert(closer)
            return nil
        }

        /// The index after the backtick run starting at `i`.
        func runEnd(_ i: Int) -> Int {
            var j = i
            while j < s.count, s[j] == "`" { j += 1 }
            return j
        }

        /// The index after the code span opening with the backtick run at `i` (CommonMark:
        /// closed by the next run of exactly the same length), or nil when none closes it.
        mutating func codeSpanEnd(_ i: Int) -> Int? {
            let open = runEnd(i)
            let length = open - i
            guard !unclosedRuns.contains(length) else { return nil }
            var j = open
            while j < s.count {
                guard s[j] == "`" else { j += 1; continue }
                let end = runEnd(j)
                if end - j == length { return end }
                j = end
            }
            unclosedRuns.insert(length)
            return nil
        }

        /// Whether the newline at `i` starts a blank line (only spaces or tabs, then a
        /// newline or the end), which ends a paragraph and so any formula.
        func blankLineFollows(_ i: Int) -> Bool {
            var j = i + 1
            while j < s.count, s[j] == " " || s[j] == "\t" { j += 1 }
            return j == s.count || s[j] == "\n"
        }

        func isWhitespace(_ c: Unicode.Scalar) -> Bool { c.properties.isWhitespace }

        func isDigit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }
        func isCapital(_ c: Unicode.Scalar) -> Bool { ("A"..."Z").contains(c) }
        func isLower(_ c: Unicode.Scalar) -> Bool { ("a"..."z").contains(c) }
        func isLetter(_ c: Unicode.Scalar) -> Bool { isLower(c) || isCapital(c) }

        func string(_ range: Range<Int>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: s[range])
            return String(view)
        }
    }
}
