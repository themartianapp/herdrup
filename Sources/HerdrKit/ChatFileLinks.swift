import Foundation

/// A single local file path match found inside plain text or inline code (`ChatFileLinks.scanSpans`).
public struct ChatFileSpan: Sendable, Equatable {
    /// Range of the matched filename text inside the scanned string, excluding outer wrappers/punctuation.
    public let range: Range<String.Index>
    /// Exact visible substring matched (line/column suffix included when present).
    public let raw: String
    /// Normalized local path with URL scheme and line/column suffixes stripped.
    public let path: String

    public init(range: Range<String.Index>, raw: String, path: String) {
        self.range = range
        self.raw = raw
        self.path = path
    }
}

/// Scans chat prompts, replies, inline code, and markdown links for safe local file paths,
/// and mints per-process unforgeable internal URLs for SwiftUI `Text` link handling.
///
/// Mirrors the shipped Herdrup Desktop `chatFiles` rules so iPhone/iPad/Mac and Desktop
/// agree on which filenames link and which paths appear in the Files list.
public enum ChatFileLinks {
    /// Internal URL scheme minted for verified local file links inside SwiftUI `Text`.
    /// Untrusted markdown input using this scheme is stripped during rendering and rejected
    /// by `filePath(from:)` because it lacks the per-process nonce.
    public static let internalScheme = "x-herdr-chat-file"

    private static let processNonce = UUID().uuidString.lowercased()
    private static let maxPathLength = 4096

    /// Curated extensions allowed for bare filenames without a directory separator.
    /// Excludes web TLDs (.com, .org, .io, .dev, .app, .ai, .co, .net, .me, .gg, .tv)
    /// and common code property/method names (.log, .map, .set, .get, .run, .end, .env).
    private static let bareExtensions: Set<String> = [
        "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs",
        "html", "htm", "css", "scss", "sass", "less", "vue", "svelte", "astro",
        "md", "mdx", "markdown", "txt", "rst", "adoc", "tex", "csv", "tsv",
        "json", "jsonc", "jsonl", "yaml", "yml", "toml", "ini", "xml",
        "rs", "go", "py", "rb", "php", "java", "kt", "kts", "scala", "swift",
        "cc", "cpp", "cxx", "hh", "hpp", "cs", "zig", "nim",
        "ex", "exs", "erl", "hrl", "hs", "ml", "mli", "clj", "cljs", "lua", "dart",
        "sql", "graphql", "gql", "proto", "tf", "hcl", "nix", "cmake", "diff", "patch",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd",
        "png", "jpg", "jpeg", "gif", "webp",
    ]

    private static let pathOnlyExtensions: Set<String> = [
        "c", "h", "r", "log", "cfg", "conf", "mk", "awk", "sed", "vim", "el", "org", "pl", "pm",
    ]

    private static let bareExtensionless: Set<String> = [
        "Makefile", "Dockerfile", "Containerfile", "Justfile", "justfile",
        "Gemfile", "Rakefile", "Vagrantfile", "Procfile", "Brewfile",
    ]

    private static let pathExtensionless: Set<String> = bareExtensionless.union([
        "README", "LICENSE", "CHANGELOG", "AUTHORS", "NOTICE", "COPYING",
    ])

    /// Well-known framework/product names that look like bare filenames in prose.
    private static let productNames: Set<String> = [
        "node.js", "next.js", "nuxt.js", "vue.js", "react.js", "three.js",
        "chart.js", "express.js", "d3.js", "p5.js", "alpine.js", "solid.js",
        "ember.js", "backbone.js", "reveal.js", "highlight.js", "prism.js",
        "marked.js", "bun.sh",
    ]

    /// Web TLDs used to reject domain-prefixed relative paths like `example.com/foo.ts`.
    private static let webTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "app", "ai", "co", "edu", "gov",
        "uk", "de", "fr", "me", "gg", "tv", "xyz", "cloud", "page", "site", "info", "biz",
    ]

    private static let secretExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "kdbx", "ovpn", "ppk", "htpasswd", "secret", "secrets", "env",
    ]

    private static let secretBasenames: Set<String> = [
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
        "authorized_keys", "known_hosts", "shadow", "gshadow", "passwd", "master.passwd",
        "sudoers", "htpasswd", "netrc", "_netrc", "pgpass",
    ]

    private static let secretKeyPrefixes: [String] = [
        "id_rsa.", "id_ed25519.", "id_ecdsa.", "id_dsa.",
    ]

    private static let secretDataStems: Set<String> = [
        "auth", "cookies", "secret", "secrets", "credential", "credentials",
        "application_default_credentials", "token", "tokens",
        "privatekey", "private-key", "private_key",
        "masterkey", "master-key", "master_key",
        "serviceaccount", "service-account", "service_account",
        "apikey", "apikeys", "api-key", "api-keys", "api_key", "api_keys",
    ]

    private static let secretDataExtensions: Set<String> = [
        "json", "yaml", "yml", "toml", "xml", "ini", "conf", "cfg", "txt", "env", "properties",
    ]

    private static let delimiters: Set<Character> = [
        ",", ";", "=", "(", ")", "[", "]", "{", "}", "<", ">",
        "\"", "'", "`", "*", "~", "—", "–", "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}",
    ]

    private static let trailingPunctuation: Set<Character> = [".", ":", "!", "?"]

    private static let invalidSegmentScalars: Set<UInt32> = [
        UInt32(UnicodeScalar("<").value),
        UInt32(UnicodeScalar(">").value),
        UInt32(UnicodeScalar("\"").value),
        UInt32(UnicodeScalar("|").value),
        UInt32(UnicodeScalar("?").value),
        UInt32(UnicodeScalar("*").value),
        UInt32(UnicodeScalar("`").value),
    ]

    private static let opaqueSchemes: [String] = [
        "data:", "javascript:", "vbscript:", "blob:", "mailto:",
    ]

    // MARK: - Internal URL minting & verification

    /// True when `url` uses this module's internal scheme (whether validly minted or forged).
    public static func isInternalURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == internalScheme
    }

    /// Mints a per-process nonce-bound internal URL for a validated local file path.
    /// Returns `nil` if `path` is not a valid local file path.
    public static func internalURL(for path: String) -> URL? {
        guard let normalized = normalizeFilePath(path, allowBare: true, fromLink: false, allowSpaces: true) else {
            return nil
        }
        var components = URLComponents()
        components.scheme = internalScheme
        components.host = processNonce
        components.path = "/open"
        components.queryItems = [URLQueryItem(name: "path", value: normalized)]
        return components.url
    }

    /// Extracts and re-validates the local file path from a URL minted by `internalURL(for:)`.
    /// Returns `nil` for web URLs, `file://` URLs, or forged internal URLs with a wrong/missing nonce.
    public static func filePath(from url: URL) -> String? {
        guard isInternalURL(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == processNonce,
              components.path == "/open",
              let raw = components.queryItems?.first(where: { $0.name == "path" })?.value
        else { return nil }
        return normalizeFilePath(raw, allowBare: true, fromLink: false, allowSpaces: true)
    }

    // MARK: - Path normalization

    /// Normalizes a raw path or link target to a clean local file path with no URL scheme and
    /// no line/column suffix, or `nil` when invalid, external, secret, dotfile, or traversal.
    public static func normalizeFilePath(
        _ raw: String,
        allowBare: Bool = true,
        fromLink: Bool = false
    ) -> String? {
        normalizeFilePath(raw, allowBare: allowBare, fromLink: fromLink, allowSpaces: false)
    }

    private static func normalizeFilePath(
        _ raw: String,
        allowBare: Bool,
        fromLink: Bool,
        allowSpaces: Bool
    ) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if fromLink, s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !s.isEmpty, s.utf8.count <= maxPathLength, !hasControlOrBidi(s) else { return nil }

        // Handle local file:// URLs; reject remote file:// hosts and all other URL schemes.
        var decoded = allowSpaces
        if s.count >= 7, s.prefix(7).lowercased() == "file://" {
            let rest = s.dropFirst(7)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            let authority = rest[..<slash]
            if !authority.isEmpty && authority.lowercased() != "localhost" { return nil }
            var pathPart = String(rest[slash...])
            if let hash = pathPart.firstIndex(of: "#") { pathPart = String(pathPart[..<hash]) }
            if let query = pathPart.firstIndex(of: "?") { pathPart = String(pathPart[..<query]) }
            guard let unescaped = percentDecodeUTF8(pathPart) else { return nil }
            s = unescaped
            decoded = true
        } else {
            if s.hasPrefix("//") || s.hasPrefix("\\\\") { return nil }
            if s.hasPrefix("#") { return nil }
            // A bare basename followed by a line number (`app.ts:42`) looks like a URI scheme.
            if hasURIScheme(stripLineColonSuffix(s)) { return nil }
            if fromLink {
                if let hash = s.firstIndex(of: "#") { s = String(s[..<hash]) }
                if let query = s.firstIndex(of: "?") { s = String(s[..<query]) }
                guard let unescaped = percentDecodeUTF8(s) else { return nil }
                s = unescaped
                decoded = true
            }
        }

        guard !s.isEmpty, s.utf8.count <= maxPathLength, !hasControlOrBidi(s) else { return nil }

        // Reject Windows drive paths, backslashes, and home-relative paths (unsupported by ChatFilePolicy).
        if s.contains("\\") || hasWindowsDrivePrefix(s) || s == "~" || s.hasPrefix("~") {
            return nil
        }

        // Strip line/column suffixes (`#L10-L20`, `:42:10`).
        s = stripLineHashSuffix(s)
        s = stripLineColonSuffix(s)

        guard !s.isEmpty, !s.hasSuffix("/") else { return nil }
        if isEmail(s) { return nil }

        // Normalize POSIX path prefix.
        let prefix: String
        var rest: String
        if s.hasPrefix("//") { return nil }
        if s.hasPrefix("/") {
            prefix = "/"
            rest = String(s.dropFirst())
        } else {
            prefix = ""
            rest = s
            while rest.hasPrefix("./") {
                rest = String(rest.dropFirst(2))
            }
        }

        guard !rest.isEmpty else { return nil }
        let rawSegments = rest.split(separator: "/", omittingEmptySubsequences: false)
        var segments: [String] = []
        segments.reserveCapacity(rawSegments.count)
        for rawSeg in rawSegments {
            if rawSeg.isEmpty { continue }
            let seg = String(rawSeg)
            if seg == "." || seg == ".." || seg.hasPrefix(".") { return nil }
            if seg.unicodeScalars.contains(where: { invalidSegmentScalars.contains($0.value) }) { return nil }
            if !decoded, seg.contains(where: isWhitespace) { return nil }
            if seg.trimmingCharacters(in: .whitespacesAndNewlines) != seg { return nil }
            segments.append(seg)
        }
        guard !segments.isEmpty else { return nil }

        let hasDir = !prefix.isEmpty || segments.count > 1
        if prefix.isEmpty, segments.count > 1, looksLikeDomainSegment(segments[0]) { return nil }

        guard let base = segments.last else { return nil }
        if !hasDir && !allowBare { return nil }
        guard isValidFilename(base, hasDir: hasDir) else { return nil }

        let normalized = prefix + segments.joined(separator: "/")
        guard normalized.utf8.count <= maxPathLength else { return nil }
        if prefix == "/", ChatFilePolicy.isBlockedSystemPath(normalized) { return nil }
        guard !ChatFilePolicy.isSecretFilename(base),
              ChatFilePolicy.classifyFileType(normalized) != nil
        else { return nil }
        return normalized
    }

    // MARK: - Plain text span scanner

    /// Scans plain text (or single-line inline code) for valid local file path spans in
    /// left-to-right order, avoiding URLs, emails, unsupported paths, and outer punctuation.
    public static func scanSpans(_ text: String) -> [ChatFileSpan] {
        guard mightContainFile(text) else { return [] }
        var spans: [ChatFileSpan] = []
        let end = text.endIndex
        var i = text.startIndex

        while i < end {
            while i < end && isWhitespace(text[i]) { i = text.index(after: i) }
            if i >= end { break }
            let chunkStart = i
            while i < end && !isWhitespace(text[i]) { i = text.index(after: i) }
            let chunkEnd = i

            let (chunkUwStart, chunkUwEnd) = stripOuterWrapper(text, start: chunkStart, end: chunkEnd)
            if isOpaqueScheme(text[chunkUwStart..<chunkUwEnd]) { continue }

            // Split chunk on comma/semicolon first so `a.ts,https://example.com/b.ts` isolates each item.
            var segStart = chunkStart
            while segStart < chunkEnd {
                var segEnd = segStart
                while segEnd < chunkEnd && text[segEnd] != "," && text[segEnd] != ";" {
                    segEnd = text.index(after: segEnd)
                }

                let (uwStart, uwEnd) = stripOuterWrapper(text, start: segStart, end: segEnd)
                let unwrapped = String(text[uwStart..<uwEnd])

                // Whole-segment URL/email checks before sub-splitting.
                if unwrapped.contains("://") {
                    if unwrapped.count >= 7, unwrapped.prefix(7).lowercased() == "file://",
                       let path = normalizeFilePath(unwrapped, allowBare: false, fromLink: false) {
                        spans.append(ChatFileSpan(range: uwStart..<uwEnd, raw: unwrapped, path: path))
                    }
                    segStart = segEnd < chunkEnd ? text.index(after: segEnd) : chunkEnd
                    continue
                }
                if isEmail(unwrapped) {
                    segStart = segEnd < chunkEnd ? text.index(after: segEnd) : chunkEnd
                    continue
                }

                // Sub-split on wrapper/delimiter characters (keeping `~/` intact when `~` starts a home path).
                var subStart = segStart
                while subStart < segEnd {
                    while subStart < segEnd && delimiters.contains(text[subStart]) && !startsHomePath(text, at: subStart, limit: segEnd) {
                        subStart = text.index(after: subStart)
                    }
                    if subStart >= segEnd { break }
                    var subEnd = subStart
                    while subEnd < segEnd {
                        let ch = text[subEnd]
                        if delimiters.contains(ch) && !(subEnd == subStart && startsHomePath(text, at: subEnd, limit: segEnd)) {
                            break
                        }
                        subEnd = text.index(after: subEnd)
                    }

                    var candEnd = subEnd
                    while candEnd > subStart {
                        let prev = text.index(before: candEnd)
                        if trailingPunctuation.contains(text[prev]) {
                            candEnd = prev
                        } else {
                            break
                        }
                    }

                    if candEnd > subStart {
                        let candidate = String(text[subStart..<candEnd])
                        let prevChar: Character? = subStart > text.startIndex ? text[text.index(before: subStart)] : nil
                        let nextChar: Character? = candEnd < end ? text[candEnd] : nil
                        // Skip email tail (`alice@copy.md`) and function calls (`foo.ts()`).
                        let blockedPrev = prevChar == "@" && !candidate.hasPrefix("/")
                        let blockedNext = nextChar == "(" && !candidate.contains("/") && !candidate.contains("\\")
                        if !blockedPrev && !blockedNext,
                           let path = normalizeFilePath(candidate, allowBare: true, fromLink: false) {
                            spans.append(ChatFileSpan(range: subStart..<candEnd, raw: candidate, path: path))
                        }
                    }

                    subStart = subEnd < segEnd ? text.index(after: subEnd) : segEnd
                }

                segStart = segEnd < chunkEnd ? text.index(after: segEnd) : chunkEnd
            }
        }

        return spans
    }

    // MARK: - Transcript extraction (Files list)

    /// Extracts unique local file paths mentioned across `turns`, deduplicated newest-first.
    /// Skips fenced code blocks, thoughts, external URLs, secrets, dotfiles, and traversals.
    public static func paths(in turns: [TranscriptTurn]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        func add(_ path: String) {
            if seen.insert(path).inserted {
                out.append(path)
            }
        }

        for turn in turns.reversed() {
            for item in turn.items.reversed() {
                switch item {
                case .work(let work):
                    // Skip thoughts (matching Desktop's skipped `thinking` entries);
                    // inspect tool steps newest first.
                    for step in work.steps.reversed() {
                        if let detail = step.detail, !detail.isEmpty {
                            extractFromMarkdown(detail, add: add)
                        }
                        if !step.intent.isEmpty {
                            extractFromMarkdown(step.intent, add: add)
                        }
                    }
                case .reply(_, let text, _):
                    extractFromMarkdown(text, add: add)
                case .note(_, _, let note):
                    extractFromMarkdown(note.title, add: add)
                    extractFromMarkdown(note.body, add: add)
                case .plan(_, let items):
                    for planItem in items {
                        extractFromMarkdown(planItem.text, add: add)
                        if let blocker = planItem.blocker {
                            extractFromMarkdown(blocker, add: add)
                        }
                    }
                case .ask(_, let ask, _):
                    for q in ask.questions {
                        extractFromMarkdown(q.question, add: add)
                    }
                    if let answers = ask.answer {
                        for ans in answers {
                            extractFromMarkdown(ans, add: add)
                        }
                    }
                    if let form = ask.form {
                        if let intro = form.introMarkdown ?? form.intro {
                            extractFromMarkdown(intro, add: add)
                        }
                        for field in form.fields {
                            if let title = field.title {
                                extractFromMarkdown(title, add: add)
                            }
                            if let desc = field.descriptionMarkdown ?? field.description {
                                extractFromMarkdown(desc, add: add)
                            }
                        }
                    }
                case .summary(_, let text):
                    extractFromMarkdown(text, add: add)
                case .topicSuggestion(_, let suggestion):
                    extractFromMarkdown(suggestion.title, add: add)
                    extractFromMarkdown(suggestion.reason, add: add)
                case .relay(_, let relay):
                    extractFromMarkdown(relay.text, add: add)
                case .turnFailed:
                    break
                }
            }

            if let attachment = turn.attachmentPrompt {
                if !attachment.caption.isEmpty {
                    extractFromMarkdown(attachment.caption, add: add)
                }
            } else if let promptText = turn.promptText {
                extractFromMarkdown(promptText, add: add)
            }
        }

        return out
    }

    /// Extracts local file paths from raw Markdown text in left-to-right order, skipping
    /// fenced code blocks and external links.
    static func extractFromMarkdown(_ text: String, add: (String) -> Void) {
        guard mightContainFile(text) else { return }
        let body = stripFencedCodeBlocks(text)
        let end = body.endIndex
        var i = body.startIndex
        var plainStart = i

        func flushPlain(upTo limit: String.Index) {
            guard limit > plainStart else { return }
            for span in scanSpans(String(body[plainStart..<limit])) {
                add(span.path)
            }
        }

        while i < end {
            let ch = body[i]

            // Inline code span: `...`
            if ch == "`" {
                var ticksEnd = i
                var ticks = 0
                while ticksEnd < end && body[ticksEnd] == "`" {
                    ticks += 1
                    ticksEnd = body.index(after: ticksEnd)
                }
                let fence = String(repeating: "`", count: ticks)
                if let closerRange = body.range(of: fence, range: ticksEnd..<end) {
                    flushPlain(upTo: i)
                    let code = String(body[ticksEnd..<closerRange.lowerBound])
                    if !code.contains("\n") && !code.contains("\r") {
                        for span in scanSpans(code) {
                            add(span.path)
                        }
                    }
                    i = closerRange.upperBound
                    plainStart = i
                    continue
                }
                i = ticksEnd
                continue
            }

            // Markdown link or image: [label](target) or ![alt](target)
            let isImageStart: Bool
            if ch == "!" {
                let next = body.index(after: i)
                isImageStart = next < end && body[next] == "["
            } else {
                isImageStart = false
            }

            if ch == "[" || isImageStart {
                let labelStart = isImageStart ? body.index(i, offsetBy: 2) : body.index(after: i)
                var labelEnd: String.Index?
                var bracketDepth = 1
                var j = labelStart
                while j < end {
                    let c = body[j]
                    if c == "\\" {
                        j = body.index(after: j)
                        if j < end { j = body.index(after: j) }
                        continue
                    }
                    if c == "\n" || c == "\r" || c == "\r\n" { break }
                    if c == "[" {
                        bracketDepth += 1
                    } else if c == "]" {
                        bracketDepth -= 1
                        if bracketDepth == 0 {
                            labelEnd = j
                            break
                        }
                    }
                    j = body.index(after: j)
                }

                if let labelEnd {
                    let afterBracket = body.index(after: labelEnd)
                    if afterBracket < end && body[afterBracket] == "(" {
                        var parenDepth = 1
                        var targetEnd: String.Index?
                        var k = body.index(after: afterBracket)
                        while k < end {
                            let c = body[k]
                            if c == "\\" {
                                k = body.index(after: k)
                                if k < end { k = body.index(after: k) }
                                continue
                            }
                            if c == "\n" || c == "\r" || c == "\r\n" { break }
                            if c == "(" {
                                parenDepth += 1
                            } else if c == ")" {
                                parenDepth -= 1
                                if parenDepth == 0 {
                                    targetEnd = k
                                    break
                                }
                            }
                            k = body.index(after: k)
                        }

                        if let targetEnd {
                            flushPlain(upTo: i)
                            let rawInner = body[body.index(after: afterBracket)..<targetEnd]
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let target: String
                            if rawInner.hasPrefix("<"), let gt = rawInner.firstIndex(of: ">"), gt > rawInner.startIndex {
                                target = String(rawInner[rawInner.index(after: rawInner.startIndex)..<gt])
                            } else if let ws = rawInner.firstIndex(where: isWhitespace) {
                                target = String(rawInner[..<ws])
                            } else {
                                target = rawInner
                            }
                            if let normalized = normalizeFilePath(target, allowBare: true, fromLink: true) {
                                add(normalized)
                            }
                            i = body.index(after: targetEnd)
                            plainStart = i
                            continue
                        }
                    }
                }
            }

            i = body.index(after: i)
        }

        flushPlain(upTo: end)
    }

    // MARK: - Private helpers

    private static func mightContainFile(_ text: String) -> Bool {
        guard text.count >= 3 else { return false }
        if text.contains(".") || text.contains("/") || text.contains("\\") { return true }
        for name in bareExtensionless {
            if text.contains(name) { return true }
        }
        return false
    }

    private static func isWhitespace(_ ch: Character) -> Bool {
        ch.isWhitespace || ch == "\u{000B}" || ch == "\u{000C}" || ch == "\u{00A0}"
    }

    private static func startsHomePath(_ text: String, at index: String.Index, limit: String.Index) -> Bool {
        guard text[index] == "~" else { return false }
        let next = text.index(after: index)
        return next < limit && text[next] == "/"
    }

    private static func stripOuterWrapper(
        _ text: String,
        start: String.Index,
        end: String.Index
    ) -> (String.Index, String.Index) {
        var s = start
        var e = end
        while s < e && delimiters.contains(text[s]) {
            s = text.index(after: s)
        }
        while e > s {
            let prev = text.index(before: e)
            let ch = text[prev]
            if delimiters.contains(ch) || trailingPunctuation.contains(ch) {
                e = prev
            } else {
                break
            }
        }
        return (s, e)
    }

    private static func isOpaqueScheme(_ slice: Substring) -> Bool {
        let lower = slice.lowercased()
        return opaqueSchemes.contains { lower.hasPrefix($0) }
    }

    private static func hasControlOrBidi(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return true }
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) { return true }
        }
        return false
    }

    private static func percentDecodeUTF8(_ input: String) -> String? {
        guard input.contains("%") else { return input }
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var idx = 0
        while idx < bytes.count {
            if bytes[idx] == 0x25 { // '%'
                guard idx + 2 < bytes.count,
                      let hi = hexNibble(bytes[idx + 1]),
                      let lo = hexNibble(bytes[idx + 2])
                else { return nil }
                out.append((hi << 4) | lo)
                idx += 3
            } else {
                out.append(bytes[idx])
                idx += 1
            }
        }
        return String(bytes: out, encoding: .utf8)
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private static func hasWindowsDrivePrefix(_ s: String) -> Bool {
        let bytes = Array(s.utf8.prefix(3))
        guard bytes.count == 3 else { return false }
        return isASCIILetter(bytes[0])
            && bytes[1] == 0x3A // ':'
            && (bytes[2] == 0x2F || bytes[2] == 0x5C) // '/' or '\\'
    }

    private static func hasURIScheme(_ s: String) -> Bool {
        var iter = s.utf8.makeIterator()
        guard let first = iter.next(), isASCIILetter(first) else { return false }
        while let byte = iter.next() {
            if byte == 0x3A { return true } // ':'
            let valid = isASCIILetter(byte) || isASCIIDigit(byte)
                || byte == 0x2B || byte == 0x2D || byte == 0x2E // '+', '-', '.'
            if !valid { return false }
        }
        return false
    }

    private static func isEmail(_ s: String) -> Bool {
        if s.contains("/") || s.contains(where: isWhitespace) { return false }
        let parts = s.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        let domain = parts[1]
        return domain.contains(".") && !domain.hasPrefix(".") && !domain.hasSuffix(".")
    }

    /// Strips trailing `#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?` (case-insensitive).
    private static func stripLineHashSuffix(_ s: String) -> String {
        guard let hashIdx = s.lastIndex(of: "#") else { return s }
        let bytes = Array(s[s.index(after: hashIdx)...].utf8)
        var p = 0
        guard p < bytes.count, bytes[p] == 0x4C || bytes[p] == 0x6C else { return s } // 'L' / 'l'
        p += 1
        guard consumeDigits(bytes, &p) else { return s }
        if p < bytes.count, bytes[p] == 0x43 || bytes[p] == 0x63 { // 'C' / 'c'
            p += 1
            guard consumeDigits(bytes, &p) else { return s }
        }
        if p < bytes.count, bytes[p] == 0x2D { // '-'
            p += 1
            if p < bytes.count, bytes[p] == 0x4C || bytes[p] == 0x6C { p += 1 }
            guard consumeDigits(bytes, &p) else { return s }
            if p < bytes.count, bytes[p] == 0x43 || bytes[p] == 0x63 {
                p += 1
                guard consumeDigits(bytes, &p) else { return s }
            }
        }
        return p == bytes.count ? String(s[..<hashIdx]) : s
    }

    /// Strips trailing `:\d+(?::\d+)?(?:-\d+(?::\d+)?)?`.
    private static func stripLineColonSuffix(_ s: String) -> String {
        let utf8 = s.utf8
        var runStart = utf8.endIndex
        while runStart > utf8.startIndex {
            let prev = utf8.index(before: runStart)
            let b = utf8[prev]
            if isASCIIDigit(b) || b == 0x3A || b == 0x2D { // digit, ':', '-'
                runStart = prev
            } else {
                break
            }
        }
        var cursor = runStart
        while cursor < utf8.endIndex {
            if utf8[cursor] == 0x3A {
                let candidate = Array(utf8[cursor..<utf8.endIndex])
                if matchesLineColonSuffix(candidate) {
                    return String(s[..<cursor])
                }
            }
            cursor = utf8.index(after: cursor)
        }
        return s
    }

    private static func matchesLineColonSuffix(_ bytes: [UInt8]) -> Bool {
        var p = 0
        guard p < bytes.count, bytes[p] == 0x3A else { return false }
        p += 1
        guard consumeDigits(bytes, &p) else { return false }
        if p < bytes.count, bytes[p] == 0x3A {
            p += 1
            guard consumeDigits(bytes, &p) else { return false }
        }
        if p < bytes.count, bytes[p] == 0x2D {
            p += 1
            guard consumeDigits(bytes, &p) else { return false }
            if p < bytes.count, bytes[p] == 0x3A {
                p += 1
                guard consumeDigits(bytes, &p) else { return false }
            }
        }
        return p == bytes.count
    }

    private static func consumeDigits(_ bytes: [UInt8], _ p: inout Int) -> Bool {
        let start = p
        while p < bytes.count && isASCIIDigit(bytes[p]) { p += 1 }
        return p > start
    }

    private static func isSecretBasename(_ base: String) -> Bool {
        let lower = base.lowercased()
        if secretBasenames.contains(lower) { return true }
        if secretKeyPrefixes.contains(where: { lower.hasPrefix($0) }) { return true }
        if let dot = lower.lastIndex(of: "."), dot > lower.startIndex {
            let stem = String(lower[..<dot])
            let ext = String(lower[lower.index(after: dot)...])
            if secretExtensions.contains(ext) { return true }
            if secretDataExtensions.contains(ext) {
                if secretDataStems.contains(stem) { return true }
                if stem.hasPrefix("service-account-") || stem.hasPrefix("service_account_")
                    || stem.hasPrefix("service-account_") || stem.hasPrefix("service_account-")
                    || stem.hasPrefix("serviceaccount-") || stem.hasPrefix("serviceaccount_") {
                    return true
                }
            }
        }
        return false
    }

    private static func looksLikeDomainSegment(_ segment: String) -> Bool {
        let lower = segment.lowercased()
        if lower.hasPrefix("www.") { return true }
        guard let dot = lower.lastIndex(of: "."), dot > lower.startIndex else { return false }
        let tld = String(lower[lower.index(after: dot)...])
        return webTLDs.contains(tld)
    }

    private static func isValidFilename(_ base: String, hasDir: Bool) -> Bool {
        guard !base.isEmpty, !base.hasPrefix(".") else { return false }
        if isSecretBasename(base) { return false }
        if hasDir ? pathExtensionless.contains(base) : bareExtensionless.contains(base) { return true }
        guard let dot = base.lastIndex(of: "."),
              dot > base.startIndex,
              base.index(after: dot) < base.endIndex
        else { return false }
        let stem = base[..<dot]
        let ext = base[base.index(after: dot)...].lowercased()
        guard let firstByte = stem.utf8.first,
              isASCIILetter(firstByte) || isASCIIDigit(firstByte) || firstByte == 0x5F // '_'
        else { return false }
        if !hasDir {
            if base.contains("@") { return false }
            if productNames.contains(base.lowercased()) { return false }
            return bareExtensions.contains(ext)
        }
        return bareExtensions.contains(ext) || pathOnlyExtensions.contains(ext)
    }

    /// Strips fenced code blocks (`` ``` `` or `~~~`) from raw Markdown text.
    private static func stripFencedCodeBlocks(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [Substring] = []
        kept.reserveCapacity(lines.count)
        var fenceChar: Character?
        var fenceLen = 0

        for line in lines {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let openChar = fenceChar {
                let noTrail = trimmed.reversed().drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" })
                if noTrail.count >= fenceLen && noTrail.allSatisfy({ $0 == openChar }) {
                    fenceChar = nil
                    fenceLen = 0
                }
            } else if let first = trimmed.first, first == "`" || first == "~" {
                let run = trimmed.prefix(while: { $0 == first })
                if run.count >= 3 {
                    fenceChar = first
                    fenceLen = run.count
                    continue
                }
                kept.append(line)
            } else {
                kept.append(line)
            }
        }
        return kept.joined(separator: "\n")
    }
}
