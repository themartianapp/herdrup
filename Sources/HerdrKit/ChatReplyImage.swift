import Foundation

/// Inline reply image parsing and local path normalization, mirroring `herdr`'s
/// `src/agent_transcript/inline_images.rs`.
///
/// Only local absolute raster image paths and `https` web addresses (`ChatWebImage.Address`)
/// referenced via Markdown `![alt](dest)` or HTML `<img src="dest" alt="...">` are extracted;
/// fenced code blocks, inline backtick code spans, HTML comments, relative paths, `..`
/// traversals, other schemes (`http:`, `data:`, etc.), non-local `file://` authorities, and
/// control characters are always rejected. Scanning is strictly linear O(N) in the input length.
public enum ChatReplyImage {
    /// Maximum accepted raw or decoded path string length in UTF-8 bytes.
    public static let maxPathBytes = 4096

    private static let maxAltScanBytes = 2048
    private static let maxHTMLTagBytes = 8192
    private static let maxTitleScanBytes = 1024
    private static let maxBracketDepth = 8
    private static let maxParenDepth = 8
    private static let fileSchemePrefix: [UInt8] = [0x66, 0x69, 0x6C, 0x65, 0x3A, 0x2F, 0x2F] // "file://"
    private static let httpsSchemePrefix: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x73, 0x3A] // "https:"

    /// A parsed image reference found inside reply text.
    public struct Reference: Equatable, Sendable {
        public enum Source: Equatable, Sendable {
            /// A normalized absolute path on the agent's machine.
            case local(path: String)
            case web(ChatWebImage.Address)
        }

        public let source: Source
        public let alt: String

        public init(source: Source, alt: String) {
            self.source = source
            self.alt = alt
        }

        public init(path: String, alt: String) {
            self.init(source: .local(path: path), alt: alt)
        }

        /// The local path, nil for a web address.
        public var path: String? {
            if case .local(let path) = source { return path }
            return nil
        }
    }

    /// Quick prefilter before running the full scanner on a reply or paragraph: the scanner's own
    /// byte-level gate, so it never misses an image the scanner finds (a Character-level
    /// `contains("![")` does when a combining mark or ZWJ joins the `[`).
    public static func mayContainImage(_ text: String) -> Bool {
        mayContainImage(text.utf8)
    }

    /// Normalizes a raw Markdown/HTML image destination or `file://` URI into a canonical
    /// POSIX local absolute path, matching `herdr`'s `normalize_local_image_path`.
    ///
    /// Rejects empty/overlong paths, ASCII control characters (including NUL/CR/LF/TAB),
    /// remote URI schemes, `file://` URIs with non-local authorities, relative paths,
    /// `..` parent-dir segments, Windows UNC prefixes, and root-only paths without a filename.
    public static func normalizeLocalImagePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let trimmedBytes = Array(trimmed.utf8)
        guard trimmedBytes.count <= maxPathBytes else { return nil }
        guard !trimmedBytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }

        let candidate: String
        if startsWithASCIICaseInsensitive(trimmedBytes, prefix: [0x66, 0x69, 0x6C, 0x65, 0x3A, 0x2F, 0x2F]) { // "file://"
            let rest = trimmedBytes[7...]
            guard let slashIndex = rest.firstIndex(of: 0x2F) else { return nil } // '/'
            let authority = rest[rest.startIndex..<slashIndex]
            if !authority.isEmpty && !equalsASCIICaseInsensitive(authority, [0x6C, 0x6F, 0x63, 0x61, 0x6C, 0x68, 0x6F, 0x73, 0x74]) { // "localhost"
                return nil
            }
            let pathBytes = Array(rest[slashIndex...])
            guard let decoded = percentDecodeUTF8(pathBytes) else { return nil }
            let decodedBytes = Array(decoded.utf8)
            guard !decodedBytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) else { return nil }
            candidate = decoded
        } else {
            candidate = trimmed
        }

        guard !candidate.isEmpty, candidate.utf8.count <= maxPathBytes else { return nil }
        guard candidate.hasPrefix("/") else { return nil }

        var components: [Substring] = []
        for part in candidate.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." {
                continue
            }
            if part == ".." {
                return nil
            }
            components.append(part)
        }
        guard !components.isEmpty else { return nil }
        return "/" + components.joined(separator: "/")
    }

    /// Extracts all normalized local image paths referenced anywhere in `markdown`, skipping
    /// fenced code blocks (including blockquote-prefixed fences), inline backtick spans, and
    /// HTML comments. Strictly linear O(N) in `markdown.utf8.count`.
    public static func extractLocalImagePaths(_ markdown: String) -> [String] {
        let bytes = Array(markdown.utf8)
        guard mayContainImage(bytes) else { return [] }
        var inHTMLComment = false
        return scanMatches(
            bytes,
            handleFences: true,
            inHTMLComment: &inHTMLComment,
            hasLaterCommentClose: false
        ).flatMap(\.references).compactMap(\.path)
    }

    /// Splits a paragraph (or blockquote) text into `.paragraph`, `.image(path:alt:)` and
    /// `.webImage(_:alt:)` blocks while skipping inline backtick code spans, HTML comments, and
    /// (when `handleFences` is true) fenced code blocks. Invalid image references stay verbatim.
    /// A link around an image follows it as a text link (`Match.link`).
    ///
    /// `inHTMLComment` propagates multi-block `<!-- ... -->` comments across block boundaries;
    /// `hasLaterCommentClose` ensures an unclosed `<!--` with no closing `-->` anywhere later
    /// in the reply does not suppress subsequent images (matching `herdr`).
    static func splitParagraph(
        _ text: String,
        handleFences: Bool = false,
        inHTMLComment: inout Bool,
        hasLaterCommentClose: Bool
    ) -> [ChatMarkdownBlock] {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return [] }

        // Fast path: neither inside a comment, nor opening a comment, nor mentioning an image.
        if !inHTMLComment && !mayContainImage(bytes) && findSubslice(bytes[...], needle: htmlCommentOpen) == nil {
            return [.paragraph(text)]
        }

        let matches = scanMatches(
            bytes,
            handleFences: handleFences,
            inHTMLComment: &inHTMLComment,
            hasLaterCommentClose: hasLaterCommentClose
        )
        if matches.isEmpty {
            return [.paragraph(text)]
        }

        var blocks: [ChatMarkdownBlock] = []
        blocks.reserveCapacity(matches.count * 2 + 1)
        var textStart = 0
        var link = ""

        func flushText(upTo end: Int) {
            let text = link + String(decoding: bytes[textStart..<end], as: UTF8.self)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                blocks.append(.paragraph(trimmed))
            }
        }

        for match in matches {
            flushText(upTo: match.range.lowerBound)
            for reference in match.references {
                switch reference.source {
                case .local(let path): blocks.append(.image(path: path, alt: reference.alt))
                case .web(let address): blocks.append(.webImage(address, alt: reference.alt))
                }
            }
            link = match.link ?? ""
            textStart = match.range.upperBound
        }
        flushText(upTo: bytes.count)
        return blocks
    }

    /// Extracts validated image references from inline text (such as a list item),
    /// removing matched references from the returned text while skipping inline backtick code
    /// spans and HTML comments. Invalid image references stay verbatim in `text`, and so does a
    /// link around an image (`Match.link`).
    static func extractInlineImages(
        _ text: String,
        inHTMLComment: inout Bool,
        hasLaterCommentClose: Bool
    ) -> (text: String, images: [Reference]) {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return (text, []) }

        if !inHTMLComment && !mayContainImage(bytes) && findSubslice(bytes[...], needle: htmlCommentOpen) == nil {
            return (text, [])
        }

        let matches = scanMatches(
            bytes,
            handleFences: false,
            inHTMLComment: &inHTMLComment,
            hasLaterCommentClose: hasLaterCommentClose
        )
        if matches.isEmpty {
            return (text, [])
        }

        return (remainingText(bytes, in: 0..<bytes.count, without: matches[...]), matches.flatMap(\.references))
    }

    /// The text in `range` without the images of `matches`, which lie in it; their links stay.
    private static func remainingText(
        _ bytes: [UInt8], in range: Range<Int>, without matches: ArraySlice<Match>
    ) -> String {
        var remaining = ""
        var cursor = range.lowerBound
        for match in matches {
            appendTextGap(String(decoding: bytes[cursor..<match.range.lowerBound], as: UTF8.self), to: &remaining)
            appendTextGap(match.link ?? "", to: &remaining)
            cursor = match.range.upperBound
        }
        appendTextGap(String(decoding: bytes[cursor..<range.upperBound], as: UTF8.self), to: &remaining)
        return remaining.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendTextGap(_ gap: String, to result: inout String) {
        guard !gap.isEmpty else { return }
        if result.isEmpty {
            result = gap
            return
        }
        if result.last?.isWhitespace == true && gap.first?.isWhitespace == true {
            var hasNewline = false
            while let last = result.last, last.isWhitespace {
                if last.isNewline { hasNewline = true }
                result.removeLast()
            }
            var idx = gap.startIndex
            while idx < gap.endIndex, gap[idx].isWhitespace {
                if gap[idx].isNewline { hasNewline = true }
                idx = gap.index(after: idx)
            }
            result.append(hasNewline ? "\n" : " ")
            result.append(contentsOf: gap[idx...])
        } else {
            result.append(gap)
        }
    }

    // MARK: - Single O(N) core scanner

    /// An image, or a link around one or more of them (`[![alt](image)](dest)`, a badge).
    private struct Match {
        let range: Range<Int>
        let references: [Reference]
        /// The link without its images: its other text, else their alt texts, else its destination.
        var link: String?
    }

    private struct ScanCursors {
        var nextCloseBracket = ForwardByteCursor(byte: 0x5D) // ']'
        var nextCloseParen = ForwardByteCursor(byte: 0x29)   // ')'
        var nextCloseGt = ForwardByteCursor(byte: 0x3E)      // '>'
        var nextDoubleQuote = ForwardByteCursor(byte: 0x22)  // '"'
        var nextSingleQuote = ForwardByteCursor(byte: 0x27)  // '\''
        var nextUnangledDestEnd = ForwardUnangledDestEndCursor()
    }

    private static func scanMatches(
        _ bytes: [UInt8],
        handleFences: Bool,
        inHTMLComment: inout Bool,
        hasLaterCommentClose: Bool
    ) -> [Match] {
        let len = bytes.count
        var matches: [Match] = []
        var i = 0

        if inHTMLComment {
            if let rel = findSubslice(bytes[...], needle: htmlCommentClose) {
                inHTMLComment = false
                i = rel + 3
            } else {
                return []
            }
        }

        var fence: (ch: UInt8, len: Int)? = nil
        var missingTickRuns: UInt64 = 0
        var missingCommentEnd = false
        var cursors = ScanCursors()
        /// The `[` still open, each with the number of matches before it.
        var openBrackets: [(at: Int, matches: Int)] = []

        while i < len {
            if handleFences {
                let atLineStart = i == 0 || bytes[i - 1] == 0x0A
                if atLineStart {
                    if let active = fence {
                        let lineEnd = nextLineEnd(bytes, from: i)
                        if isClosingFence(bytes[i..<lineEnd], fenceCh: active.ch, minLen: active.len) {
                            fence = nil
                        }
                        i = advancePastNewline(bytes, lineEnd: lineEnd)
                        continue
                    }
                    let lineEnd = nextLineEnd(bytes, from: i)
                    if let opened = openingFence(bytes[i..<lineEnd]) {
                        fence = opened
                        i = advancePastNewline(bytes, lineEnd: lineEnd)
                        continue
                    }
                }
            }

            switch bytes[i] {
            case 0x60: // '`'
                let runLen = countByteRun(bytes, from: i, needle: 0x60)
                let afterOpen = i + runLen
                let cachedMiss = runLen < 64 && (missingTickRuns & (UInt64(1) << runLen)) != 0
                if !cachedMiss {
                    if let closeEnd = findClosingBacktickRun(bytes, from: afterOpen, targetLen: runLen) {
                        i = closeEnd
                        continue
                    }
                    if runLen < 64 {
                        missingTickRuns |= UInt64(1) << runLen
                    }
                }
                i = afterOpen

            case 0x21 where i + 1 < len && bytes[i + 1] == 0x5B && !isEscaped(bytes, at: i): // "!["
                if let bracket = cursors.nextCloseBracket.next(in: bytes, from: i + 2),
                   bracket - (i + 2) < maxAltScanBytes,
                   cursors.nextCloseParen.next(in: bytes, from: bracket + 1) != nil
                {
                    if let parsed = parseMarkdownImage(bytes, bangPos: i, cursors: &cursors) {
                        if let source = imageSource(parsed.dest) {
                            matches.append(Match(
                                range: i..<parsed.next,
                                references: [Reference(source: source, alt: parsed.alt)]
                            ))
                        }
                        i = parsed.next
                        continue
                    }
                }
                i += 1

            case 0x5B where !isEscaped(bytes, at: i): // '['
                openBrackets.append((at: i, matches: matches.count))
                i += 1

            case 0x5D where !isEscaped(bytes, at: i): // ']'
                if let open = openBrackets.popLast(), open.matches < matches.count,
                   i + 1 < len, bytes[i + 1] == 0x28, // '('
                   let parsed = parseDestination(bytes, openParen: i + 1, isImage: false, cursors: &cursors)
                {
                    let held = matches[open.matches...]
                    let references = held.flatMap(\.references)
                    var label = remainingText(bytes, in: (open.at + 1)..<i, without: held)
                    if label.isEmpty {
                        let alts = references.map(\.alt).filter { !$0.isEmpty }.joined(separator: ", ")
                        label = linkLabel(alts.isEmpty ? unescapeMarkdown(parsed.raw, entities: true) : alts)
                    }
                    matches.removeSubrange(open.matches...)
                    matches.append(Match(
                        range: open.at..<parsed.next,
                        references: references,
                        link: "[" + label + String(decoding: bytes[i..<parsed.next], as: UTF8.self)
                    ))
                    openBrackets.removeAll() // a link is never inside another link
                    i = parsed.next
                    continue
                }
                i += 1

            case 0x3C where !isEscaped(bytes, at: i): // '<'
                if startsWith(bytes, at: i, needle: htmlCommentOpen) {
                    if !missingCommentEnd {
                        if let rel = findSubslice(bytes[(i + 4)...], needle: htmlCommentClose) {
                            i = i + 4 + rel + 3
                            continue
                        }
                        missingCommentEnd = true
                        if hasLaterCommentClose {
                            inHTMLComment = true
                            return matches
                        }
                    }
                    i += 4
                    continue
                }
                if isImgTagStart(bytes, at: i),
                   let gt = cursors.nextCloseGt.next(in: bytes, from: i + 4),
                   gt - i < maxHTMLTagBytes
                {
                    if let parsed = parseHTMLImgTag(bytes, ltPos: i) {
                        if let src = parsed.src, let source = imageSource(src) {
                            matches.append(Match(
                                range: i..<parsed.next,
                                references: [Reference(source: source, alt: parsed.alt ?? "")]
                            ))
                        }
                        i = parsed.next
                        continue
                    }
                }
                i += 1

            default:
                i += 1
            }
        }

        return matches
    }

    private static func imageSource(_ dest: String) -> Reference.Source? {
        normalizeLocalImagePath(dest).map { .local(path: $0) } ?? ChatWebImage.Address(dest).map { .web($0) }
    }

    // MARK: - Monotonic O(N) lookahead & byte-level Markdown/HTML scanners

    /// Amortized O(1) forward cursor for finding the next occurrence of a single delimiter byte
    /// (`]`, `)`, `>`, `"`, `'`). Its internal scan position only ever advances forward,
    /// guaranteeing O(N) total work across the entire input even on adversarial repeated prefixes.
    private struct ForwardByteCursor {
        let byte: UInt8
        private var scannedTo: Int = 0
        private var nextPos: Int? = nil
        private var exhausted: Bool = false

        init(byte: UInt8) { self.byte = byte }

        mutating func next(in bytes: [UInt8], from start: Int) -> Int? {
            if exhausted { return nil }
            if let pos = nextPos, pos >= start { return pos }
            var idx = max(start, scannedTo)
            while idx < bytes.count {
                if bytes[idx] == byte {
                    scannedTo = idx + 1
                    nextPos = idx
                    return idx
                }
                idx += 1
            }
            scannedTo = bytes.count
            nextPos = nil
            exhausted = true
            return nil
        }
    }

    /// Amortized O(1) forward cursor for finding the next byte that can end an un-angled
    /// Markdown image destination: `)` (`0x29`), space/tab/newline/control (`<= 0x20`), or DEL
    /// (`0x7F`). Rejects unclosed repeated prefixes like `"![a](/x" * 140_000 + ")"` in O(1).
    private struct ForwardUnangledDestEndCursor {
        private var scannedTo: Int = 0
        private var nextPos: Int? = nil
        private var exhausted: Bool = false

        mutating func next(in bytes: [UInt8], from start: Int) -> Int? {
            if exhausted { return nil }
            if let pos = nextPos, pos >= start { return pos }
            var idx = max(start, scannedTo)
            while idx < bytes.count {
                let b = bytes[idx]
                if b == 0x29 || b <= 0x20 || b == 0x7F {
                    scannedTo = idx + 1
                    nextPos = idx
                    return idx
                }
                idx += 1
            }
            scannedTo = bytes.count
            nextPos = nil
            exhausted = true
            return nil
        }
    }

    private static func hasPlausibleImagePrefix(_ bytes: [UInt8], at pos: Int) -> Bool {
        guard pos < bytes.count else { return false }
        let first = bytes[pos]
        if first == 0x2F { return true } // '/'
        if first == 0x5C, pos + 1 < bytes.count, bytes[pos + 1] == 0x2F { return true } // '\/'
        if (first == 0x66 || first == 0x46), pos + fileSchemePrefix.count <= bytes.count {
            return equalsASCIICaseInsensitive(bytes[pos..<(pos + fileSchemePrefix.count)], fileSchemePrefix)
        }
        if (first == 0x68 || first == 0x48), pos + httpsSchemePrefix.count <= bytes.count {
            return equalsASCIICaseInsensitive(bytes[pos..<(pos + httpsSchemePrefix.count)], httpsSchemePrefix)
        }
        return false
    }

    /// Whether `bytes` hold `![` or a case-insensitive `<img`, in one pass without copying.
    private static func mayContainImage<Bytes: Sequence>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        var previous: UInt8 = 0
        var imgMatched = 0 // bytes of "<img" matched so far; '<' occurs only first, so a mismatch restarts there
        for b in bytes {
            if previous == 0x21, b == 0x5B { return true } // "!["
            let lower = toLowerASCII(b)
            if lower == imgTagOpen[imgMatched] {
                imgMatched += 1
                if imgMatched == imgTagOpen.count { return true }
            } else {
                imgMatched = lower == 0x3C ? 1 : 0
            }
            previous = b
        }
        return false
    }

    private static let imgTagOpen: [UInt8] = [0x3C, 0x69, 0x6D, 0x67] // "<img"

    private static let htmlCommentOpen: [UInt8] = [0x3C, 0x21, 0x2D, 0x2D] // "<!--"
    private static let htmlCommentClose: [UInt8] = [0x2D, 0x2D, 0x3E]      // "-->"

    private static func parseMarkdownImage(
        _ bytes: [UInt8],
        bangPos: Int,
        cursors: inout ScanCursors
    ) -> (alt: String, dest: String, next: Int)? {
        let len = bytes.count
        var i = bangPos + 2
        let altStart = i
        let scanLimit = min(len, i + maxAltScanBytes)
        var bracketDepth = 1

        while i < scanLimit {
            switch bytes[i] {
            case 0x5C where i + 1 < len: // '\\'
                i += 2
            case 0x5B: // '['
                bracketDepth += 1
                if bracketDepth > maxBracketDepth { return nil }
                i += 1
            case 0x5D: // ']'
                bracketDepth -= 1
                if bracketDepth == 0 {
                    break
                }
                i += 1
            case 0x0A where i + 1 < len && bytes[i + 1] == 0x0A:
                return nil
            default:
                i += 1
            }
            if bracketDepth == 0 { break }
        }
        guard bracketDepth == 0 else { return nil }
        let altEnd = i
        let openParen = i + 1
        guard openParen < len, bytes[openParen] == 0x28, // '('
              let parsed = parseDestination(bytes, openParen: openParen, isImage: true, cursors: &cursors)
        else { return nil }

        let alt = unescapeMarkdown(bytes[altStart..<altEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        // herdr compares a local path as it is written and a web address with its entities decoded.
        let isWeb = parsed.raw.first.map(toLowerASCII) == httpsSchemePrefix[0]
        return (alt: alt, dest: unescapeMarkdown(parsed.raw, entities: isWeb), next: parsed.next)
    }

    /// The raw destination in the `(dest "title")` of an image or a link, and where it ends.
    /// An image's has to look like one that is shown (`hasPlausibleImagePrefix`).
    private static func parseDestination(
        _ bytes: [UInt8],
        openParen: Int,
        isImage: Bool,
        cursors: inout ScanCursors
    ) -> (raw: ArraySlice<UInt8>, next: Int)? {
        let len = bytes.count
        var p = skipSpacesAndOneNewline(bytes, from: openParen + 1)
        guard p < len else { return nil }

        let rawDestSlice: ArraySlice<UInt8>
        let afterDest: Int
        if bytes[p] == 0x3C { // '<'
            let start = p + 1
            guard !isImage || hasPlausibleImagePrefix(bytes, at: start) else { return nil }
            guard let gt = cursors.nextCloseGt.next(in: bytes, from: start),
                  gt - start <= maxPathBytes
            else { return nil }
            let destScanLimit = min(len, start + maxPathBytes + 1)
            var j = start
            var foundEnd: Int?
            while j < destScanLimit {
                switch bytes[j] {
                case 0x5C where j + 1 < len:
                    j += 2
                case 0x3E: // '>'
                    foundEnd = j
                case 0x0A, 0x0D, 0x3C:
                    return nil
                default:
                    j += 1
                }
                if foundEnd != nil { break }
            }
            guard let end = foundEnd else { return nil }
            rawDestSlice = bytes[start..<end]
            afterDest = end + 1
        } else {
            let start = p
            guard !isImage || hasPlausibleImagePrefix(bytes, at: start) else { return nil }
            guard let term = cursors.nextUnangledDestEnd.next(in: bytes, from: start),
                  term - start <= maxPathBytes
            else { return nil }
            let destScanLimit = min(len, start + maxPathBytes + 1)
            var j = start
            var parenDepth = 0
            while j < destScanLimit {
                let b = bytes[j]
                if b == 0x5C, j + 1 < len, isASCIIPunctuation(bytes[j + 1]) {
                    j += 2
                } else if b == 0x28 { // '('
                    parenDepth += 1
                    if parenDepth > maxParenDepth { return nil }
                    j += 1
                } else if b == 0x29 { // ')'
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                    j += 1
                } else if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    break
                } else if b < 0x20 || b == 0x7F {
                    return nil
                } else {
                    j += 1
                }
            }
            guard parenDepth == 0, j > start, j < destScanLimit else { return nil }
            rawDestSlice = bytes[start..<j]
            afterDest = j
        }

        // Optional whitespace + optional title ("...", '...', (...)) + ')'.
        p = skipSpacesAndOneNewline(bytes, from: afterDest)
        guard p < len else { return nil }
        if bytes[p] != 0x29 { // ')'
            guard p > afterDest else { return nil }
            let closeDelim: UInt8
            switch bytes[p] {
            case 0x22: closeDelim = 0x22 // '"'
            case 0x27: closeDelim = 0x27 // '\''
            case 0x28: closeDelim = 0x29 // '(' -> ')'
            default: return nil
            }
            p += 1
            let titleLimit = min(len, p + maxTitleScanBytes)
            let hasTitleCloser: Bool
            switch closeDelim {
            case 0x22:
                hasTitleCloser = cursors.nextDoubleQuote.next(in: bytes, from: p).map { $0 < titleLimit } ?? false
            case 0x27:
                hasTitleCloser = cursors.nextSingleQuote.next(in: bytes, from: p).map { $0 < titleLimit } ?? false
            default:
                hasTitleCloser = cursors.nextCloseParen.next(in: bytes, from: p).map { $0 < titleLimit } ?? false
            }
            guard hasTitleCloser else { return nil }
            var closed = false
            while p < titleLimit {
                if bytes[p] == 0x5C, p + 1 < len {
                    p += 2
                    continue
                }
                if bytes[p] == closeDelim {
                    p += 1
                    closed = true
                    break
                }
                if bytes[p] == 0x0A, p + 1 < len, bytes[p + 1] == 0x0A {
                    return nil
                }
                p += 1
            }
            guard closed else { return nil }
            p = skipSpacesAndOneNewline(bytes, from: p)
            guard p < len, bytes[p] == 0x29 else { return nil }
        }

        return (raw: rawDestSlice, next: p + 1)
    }

    private static func isImgTagStart(_ bytes: [UInt8], at pos: Int) -> Bool {
        guard pos + 4 < bytes.count, bytes[pos] == 0x3C else { return false } // '<'
        guard equalsASCIICaseInsensitive(bytes[(pos + 1)..<(pos + 4)], [0x69, 0x6D, 0x67]) else { return false } // "img"
        let b = bytes[pos + 4]
        return b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2F || b == 0x3E
    }

    private static func parseHTMLImgTag(_ bytes: [UInt8], ltPos: Int) -> (src: String?, alt: String?, next: Int)? {
        let len = bytes.count
        let scanLimit = min(len, ltPos + maxHTMLTagBytes)
        var i = ltPos + 4
        var src: String?
        var alt: String?

        while i < scanLimit {
            while i < scanLimit {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2F {
                    i += 1
                } else {
                    break
                }
            }
            guard i < scanLimit else { break }
            if bytes[i] == 0x3E { // '>'
                return (src: src, alt: alt, next: i + 1)
            }
            if bytes[i] == 0x3C { // '<' cannot appear outside quotes in an HTML tag
                return nil
            }

            let nameStart = i
            while i < scanLimit {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
                    || b == 0x3D || b == 0x3E || b == 0x3C || b == 0x2F || b == 0x22 || b == 0x27
                {
                    break
                }
                i += 1
            }
            let attrName = bytes[nameStart..<i]
            if attrName.isEmpty {
                if i < scanLimit, bytes[i] == 0x3C { return nil }
                i += 1
                continue
            }

            var j = i
            while j < scanLimit, bytes[j] == 0x20 || bytes[j] == 0x09 || bytes[j] == 0x0A || bytes[j] == 0x0D {
                j += 1
            }
            if j >= scanLimit || bytes[j] != 0x3D { // '='
                i = j
                continue
            }
            i = j + 1
            while i < scanLimit, bytes[i] == 0x20 || bytes[i] == 0x09 || bytes[i] == 0x0A || bytes[i] == 0x0D {
                i += 1
            }
            guard i < scanLimit else { break }

            let rawValSlice: ArraySlice<UInt8>
            if bytes[i] == 0x22 || bytes[i] == 0x27 { // '"' or '\''
                let quote = bytes[i]
                let valStart = i + 1
                var k = valStart
                while k < scanLimit, bytes[k] != quote {
                    if bytes[k] == 0x0A, k + 1 < len, bytes[k + 1] == 0x0A {
                        return nil
                    }
                    k += 1
                }
                guard k < scanLimit else { return nil }
                i = k + 1
                rawValSlice = bytes[valStart..<k]
            } else {
                let valStart = i
                while i < scanLimit {
                    let b = bytes[i]
                    if b == 0x3C { // '<' forbidden in unquoted attribute values (CommonMark §6.6)
                        return nil
                    }
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x3E {
                        break
                    }
                    i += 1
                }
                rawValSlice = bytes[valStart..<i]
            }

            if src == nil, equalsASCIICaseInsensitive(attrName, [0x73, 0x72, 0x63]) { // "src"
                src = decodeHTMLEntities(String(decoding: rawValSlice, as: UTF8.self))
            } else if alt == nil, equalsASCIICaseInsensitive(attrName, [0x61, 0x6C, 0x74]) { // "alt"
                alt = decodeHTMLEntities(String(decoding: rawValSlice, as: UTF8.self))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return nil
    }

    // MARK: - String & Byte Helpers

    private static func skipSpacesAndOneNewline(_ bytes: [UInt8], from start: Int) -> Int {
        var i = start
        while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x09 { i += 1 }
        if i < bytes.count, bytes[i] == 0x0D { i += 1 }
        if i < bytes.count, bytes[i] == 0x0A {
            i += 1
            while i < bytes.count, bytes[i] == 0x20 || bytes[i] == 0x09 { i += 1 }
        }
        return i
    }

    private static func unescapeMarkdown(_ bytes: ArraySlice<UInt8>, entities: Bool = false) -> String {
        guard bytes.contains(where: { $0 == 0x5C || (entities && $0 == 0x26) }) else { // '\\', '&'
            return String(decoding: bytes, as: UTF8.self)
        }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = bytes.startIndex
        while i < bytes.endIndex {
            if bytes[i] == 0x5C, i + 1 < bytes.endIndex, isASCIIPunctuation(bytes[i + 1]) {
                out.append(bytes[i + 1])
                i += 2
            } else if entities, let entity = htmlEntity(bytes, at: i) {
                out.append(contentsOf: String(entity.scalar).utf8)
                i = entity.next
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// `text` as the label of a Markdown link: what Markdown or a formula would read as its own
    /// is written as an entity.
    private static func linkLabel(_ text: String) -> String {
        var label = ""
        for scalar in text.unicodeScalars {
            if "\\[]*_`~<&$".unicodeScalars.contains(scalar) {
                label += "&#\(scalar.value);"
            } else {
                label.unicodeScalars.append(scalar)
            }
        }
        return label
    }

    private static func isASCIIPunctuation(_ b: UInt8) -> Bool {
        (b >= 0x21 && b <= 0x2F)
            || (b >= 0x3A && b <= 0x40)
            || (b >= 0x5B && b <= 0x60)
            || (b >= 0x7B && b <= 0x7E)
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if let entity = htmlEntity(bytes[...], at: i) {
                out.append(contentsOf: String(entity.scalar).utf8)
                i = entity.next
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// What the entity at `pos` stands for, and where it ends.
    private static func htmlEntity(_ bytes: ArraySlice<UInt8>, at pos: Int) -> (scalar: UnicodeScalar, next: Int)? {
        guard bytes[pos] == 0x26, // '&'
              let semi = bytes[(pos + 1)...].prefix(12).firstIndex(of: 0x3B), // ';'
              let scalar = decodeOneHTMLEntity(String(decoding: bytes[(pos + 1)..<semi], as: UTF8.self))
        else { return nil }
        return (scalar, semi + 1)
    }

    private static func decodeOneHTMLEntity(_ entity: String) -> UnicodeScalar? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                guard let code = UInt32(entity.dropFirst(2), radix: 16),
                      code != 0,
                      let scalar = UnicodeScalar(code)
                else { return nil }
                return scalar
            }
            if entity.hasPrefix("#") {
                guard let code = UInt32(entity.dropFirst(1), radix: 10),
                      code != 0,
                      let scalar = UnicodeScalar(code)
                else { return nil }
                return scalar
            }
            return nil
        }
    }

    private static func percentDecodeUTF8(_ bytes: [UInt8]) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25 { // '%'
                guard i + 2 < bytes.count,
                      let hi = hexVal(bytes[i + 1]),
                      let lo = hexVal(bytes[i + 2])
                else { return nil }
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(bytes: out, encoding: .utf8)
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x61...0x66: return b - 0x61 + 10
        case 0x41...0x46: return b - 0x41 + 10
        default: return nil
        }
    }

    private static func toLowerASCII(_ b: UInt8) -> UInt8 {
        (b >= 0x41 && b <= 0x5A) ? b + 32 : b
    }

    private static func equalsASCIICaseInsensitive(_ slice: ArraySlice<UInt8>, _ lowerTarget: [UInt8]) -> Bool {
        guard slice.count == lowerTarget.count else { return false }
        var idx = slice.startIndex
        for expected in lowerTarget {
            if toLowerASCII(slice[idx]) != expected { return false }
            idx += 1
        }
        return true
    }

    private static func startsWithASCIICaseInsensitive(_ bytes: [UInt8], prefix lowerTarget: [UInt8]) -> Bool {
        guard bytes.count >= lowerTarget.count else { return false }
        for i in 0..<lowerTarget.count {
            if toLowerASCII(bytes[i]) != lowerTarget[i] { return false }
        }
        return true
    }

    private static func startsWith(_ bytes: [UInt8], at pos: Int, needle: [UInt8]) -> Bool {
        guard pos + needle.count <= bytes.count else { return false }
        for j in 0..<needle.count {
            if bytes[pos + j] != needle[j] { return false }
        }
        return true
    }

    private static func findSubslice(_ slice: ArraySlice<UInt8>, needle: [UInt8]) -> Int? {
        let n = needle.count
        guard n > 0, slice.count >= n else { return nil }
        let base = slice.startIndex
        let limit = slice.count - n
        for offset in 0...limit {
            var matched = true
            for j in 0..<n {
                if slice[base + offset + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return offset }
        }
        return nil
    }

    private static func nextLineEnd(_ bytes: [UInt8], from start: Int) -> Int {
        var i = start
        while i < bytes.count, bytes[i] != 0x0A { i += 1 }
        return i
    }

    private static func advancePastNewline(_ bytes: [UInt8], lineEnd: Int) -> Int {
        (lineEnd < bytes.count && bytes[lineEnd] == 0x0A) ? lineEnd + 1 : lineEnd
    }

    private static func stripQuoteAndIndent(_ line: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var rest = line
        if rest.last == 0x0D { rest = rest.dropLast() }
        while true {
            var spaces = 0
            var idx = rest.startIndex
            while idx < rest.endIndex, rest[idx] == 0x20 {
                spaces += 1
                idx += 1
            }
            if spaces <= 3, idx < rest.endIndex, rest[idx] == 0x3E { // '>'
                rest = rest[(idx + 1)...]
                if rest.first == 0x20 { rest = rest.dropFirst() }
                continue
            }
            break
        }
        var spaces = 0
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx] == 0x20 {
            spaces += 1
            idx += 1
        }
        if spaces > 3 { return rest[rest.endIndex..<rest.endIndex] }
        return rest[idx...]
    }

    private static func openingFence(_ line: ArraySlice<UInt8>) -> (ch: UInt8, len: Int)? {
        let rest = stripQuoteAndIndent(line)
        guard let ch = rest.first, ch == 0x60 || ch == 0x7E else { return nil } // '`' or '~'
        var count = 0
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx] == ch {
            count += 1
            idx += 1
        }
        guard count >= 3 else { return nil }
        if ch == 0x60, rest[idx...].contains(0x60) { return nil }
        return (ch, count)
    }

    private static func isClosingFence(_ line: ArraySlice<UInt8>, fenceCh: UInt8, minLen: Int) -> Bool {
        let rest = stripQuoteAndIndent(line)
        guard rest.first == fenceCh else { return false }
        var count = 0
        var idx = rest.startIndex
        while idx < rest.endIndex, rest[idx] == fenceCh {
            count += 1
            idx += 1
        }
        guard count >= minLen else { return false }
        return rest[idx...].allSatisfy { $0 == 0x20 || $0 == 0x09 }
    }

    private static func countByteRun(_ bytes: [UInt8], from start: Int, needle: UInt8) -> Int {
        var n = 0
        while start + n < bytes.count, bytes[start + n] == needle { n += 1 }
        return n
    }

    private static func findClosingBacktickRun(_ bytes: [UInt8], from start: Int, targetLen: Int) -> Int? {
        var i = start
        while i < bytes.count {
            if bytes[i] == 0x60 {
                let run = countByteRun(bytes, from: i, needle: 0x60)
                if run == targetLen { return i + run }
                i += run
            } else {
                i += 1
            }
        }
        return nil
    }

    private static func isEscaped(_ bytes: [UInt8], at pos: Int) -> Bool {
        var backslashes = 0
        var idx = pos
        while idx > 0, bytes[idx - 1] == 0x5C {
            backslashes += 1
            idx -= 1
        }
        return backslashes % 2 == 1
    }
}
