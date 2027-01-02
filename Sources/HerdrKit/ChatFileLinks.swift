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
/// agree on which filenames link. The Files tab uses Gram, not this scanner.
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

    /// The path of a tapped link, also of a file `normalizeFilePath` does not take: a PDF, a type the app does not
    /// know, a hidden file, a folder. The opener shows it or says why not. `nil` for an address, also one without a
    /// scheme (`example.com/docs`, `localhost:3000`), and for a heading.
    public static func linkedPath(_ href: String) -> String? {
        guard var path = namedPath(href, fromLink: true, allowSpaces: false)?.path else { return nil }
        while path.hasPrefix("./"), path.count > 2 { path = String(path.dropFirst(2)) }
        // Without a port: `127.0.0.1:8080/docs` is an address too.
        let first = String(path.prefix { $0 != "/" }).replacingOccurrences(of: ":[0-9]+$", with: "", options: .regularExpression)
        if looksLikeDomainSegment(first) { return nil }
        let numbers = first.split(separator: ".", omittingEmptySubsequences: false)
        if numbers.count == 4, numbers.allSatisfy({ UInt8($0) != nil }) { return nil }
        // `main.c:10` is a file, `localhost:3000` and `tel:123` are not.
        if hasURIScheme(href.trimmingCharacters(in: .whitespacesAndNewlines)), !path.contains("."), !path.contains("/") { return nil }
        return path
    }

    /// The path a raw path or link target names, without `file://`, query, heading and line numbers, and whether it
    /// was percent-decoded. `nil` for an address, a heading, an e-mail address or a path of another computer.
    private static func namedPath(_ raw: String, fromLink: Bool, allowSpaces: Bool) -> (path: String, decoded: Bool)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if fromLink, s.hasPrefix("<"), s.hasSuffix(">"), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !s.isEmpty, s.utf8.count <= maxPathLength, !ChatFilePolicy.hasControlOrBidiChars(s) else { return nil }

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

        guard !s.isEmpty, s.utf8.count <= maxPathLength, !ChatFilePolicy.hasControlOrBidiChars(s) else { return nil }

        // Reject Windows drive paths and backslashes (unsupported by ChatFilePolicy).
        if s.contains("\\") || ChatFilePolicy.isWindowsDrivePath(s) { return nil }

        // Strip line/column suffixes (`#L10-L20`, `:42:10`).
        s = stripLineHashSuffix(s)
        s = stripLineColonSuffix(s)

        return s.isEmpty || s.hasPrefix("//") || isEmail(s) ? nil : (s, decoded)
    }

    private static func normalizeFilePath(
        _ raw: String,
        allowBare: Bool,
        fromLink: Bool,
        allowSpaces: Bool
    ) -> String? {
        guard let (s, decoded) = namedPath(raw, fromLink: fromLink, allowSpaces: allowSpaces),
              !s.hasPrefix("~"), !s.hasSuffix("/") else { return nil }

        // Normalize POSIX path prefix.
        let prefix: String
        var rest: String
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
            if rawSeg.hasPrefix("$") && rawSeg.dropFirst().first.map({ $0.isLetter || $0 == "_" || $0 == "{" }) == true { return nil }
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

    private static func looksLikeDomainSegment(_ segment: String) -> Bool {
        let lower = segment.lowercased()
        if lower.hasPrefix("www.") { return true }
        guard let dot = lower.lastIndex(of: "."), dot > lower.startIndex else { return false }
        let tld = String(lower[lower.index(after: dot)...])
        return webTLDs.contains(tld)
    }

    private static func isValidFilename(_ base: String, hasDir: Bool) -> Bool {
        guard !base.isEmpty, !base.hasPrefix(".") else { return false }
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

}
