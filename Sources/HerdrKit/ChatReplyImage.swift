import Foundation

/// Inline reply image parsing and local path normalization, mirroring `herdr`'s
/// `src/agent_transcript/inline_images.rs`.
///
/// Only local absolute raster image paths referenced via Markdown `![alt](dest)` or
/// HTML `<img src="dest" alt="...">` are extracted; fenced code blocks, inline backtick
/// code spans, HTML comments, relative paths, `..` traversals, non-local schemes
/// (`http:`, `https:`, `data:`, etc.), non-local `file://` authorities, and control
/// characters are always rejected. Scanning is strictly linear O(N) in the input length.
public enum ChatReplyImage {
    /// Maximum accepted raw or decoded path string length in UTF-8 bytes.
    public static let maxPathBytes = 4096

    private static let maxAltScanBytes = 2048
    private static let maxHTMLTagBytes = 8192

    /// A parsed local image reference found inside reply text.
    public struct Reference: Equatable, Sendable {
        public let path: String
        public let alt: String

        public init(path: String, alt: String) {
            self.path = path
            self.alt = alt
        }
    }

    /// Quick prefilter before running the full scanner on a reply or paragraph.
    public static func mayContainImage(_ text: String) -> Bool {
        text.contains("![") || containsASCIICaseInsensitive(Array(text.utf8), needle: [0x3C, 0x69, 0x6D, 0x67]) // "<img"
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
        let len = bytes.count
        var out: [String] = []
        var i = 0

        var fence: (ch: UInt8, len: Int)? = nil
        var missingTickRuns: UInt64 = 0
        var missingCommentEnd = false
        var nextCloseBracket = ForwardByteCursor(byte: 0x5D) // ']'
        var nextCloseParen = ForwardByteCursor(byte: 0x29)   // ')'
        var nextCloseGt = ForwardByteCursor(byte: 0x3E)      // '>'

        while i < len {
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
                if let bracket = nextCloseBracket.next(in: bytes, from: i + 2),
                   bracket - (i + 2) < maxAltScanBytes,
                   nextCloseParen.next(in: bytes, from: bracket + 1) != nil
                {
                    if case .found(_, let dest, let next) = parseMarkdownImage(bytes, bangPos: i) {
                        if let path = normalizeLocalImagePath(dest) {
                            out.append(path)
                        }
                        i = next
                        continue
                    }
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
                    }
                    i += 4
                    continue
                }
                if isImgTagStart(bytes, at: i),
                   let gt = nextCloseGt.next(in: bytes, from: i + 4),
                   gt - i < maxHTMLTagBytes
                {
                    if case .found(let src, _, let next) = parseHTMLImgTag(bytes, ltPos: i) {
                        if let src, let path = normalizeLocalImagePath(src) {
                            out.append(path)
                        }
                        i = next
                        continue
                    }
                }
                i += 1

            default:
                i += 1
            }
        }

        return out
    }

    /// Splits a paragraph's text into `.paragraph` and `.image(path:alt:)` blocks while
    /// skipping inline backtick code spans and HTML comments. Non-local or invalid image
    /// references stay in the surrounding paragraph text verbatim.
    ///
    /// `inHTMLComment` propagates multi-paragraph `<!-- ... -->` comments across paragraph
    /// boundaries; `hasLaterCommentClose` ensures an unclosed `<!--` with no closing `-->`
    /// anywhere later in the reply does not suppress subsequent images (matching `herdr`).
    static func splitParagraph(
        _ text: String,
        inHTMLComment: inout Bool,
        hasLaterCommentClose: Bool
    ) -> [ChatMarkdownBlock] {
        let bytes = Array(text.utf8)
        let len = bytes.count
        guard len > 0 else { return [] }

        // Fast path: neither inside a comment, nor opening a comment, nor mentioning an image.
        let hasCommentOpen = findSubslice(bytes[...], needle: htmlCommentOpen) != nil
        if !inHTMLComment && !hasCommentOpen && !mayContainImage(bytes) {
            return [.paragraph(text)]
        }

        var blocks: [ChatMarkdownBlock] = []
        var textStart = 0
        var i = 0
        var missingTickRuns: UInt64 = 0
        var missingCommentEnd = false
        var nextCloseBracket = ForwardByteCursor(byte: 0x5D) // ']'
        var nextCloseParen = ForwardByteCursor(byte: 0x29)   // ')'
        var nextCloseGt = ForwardByteCursor(byte: 0x3E)      // '>'

        func flushText(upTo end: Int) {
            guard end > textStart else { return }
            let slice = String(decoding: bytes[textStart..<end], as: UTF8.self)
            let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                blocks.append(.paragraph(trimmed))
            }
        }

        if inHTMLComment {
            if let rel = findSubslice(bytes[...], needle: htmlCommentClose) {
                inHTMLComment = false
                i = rel + 3
            } else {
                // Still inside an HTML comment that closes in a later paragraph.
                return [.paragraph(text)]
            }
        }

        while i < len {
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
                if let bracket = nextCloseBracket.next(in: bytes, from: i + 2),
                   bracket - (i + 2) < maxAltScanBytes,
                   nextCloseParen.next(in: bytes, from: bracket + 1) != nil
                {
                    if case .found(let alt, let dest, let next) = parseMarkdownImage(bytes, bangPos: i) {
                        if let path = normalizeLocalImagePath(dest) {
                            flushText(upTo: i)
                            blocks.append(.image(path: path, alt: alt))
                            textStart = next
                        }
                        i = next
                        continue
                    }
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
                            i = len
                            continue
                        }
                    }
                    i += 4
                    continue
                }
                if isImgTagStart(bytes, at: i),
                   let gt = nextCloseGt.next(in: bytes, from: i + 4),
                   gt - i < maxHTMLTagBytes
                {
                    if case .found(let src, let alt, let next) = parseHTMLImgTag(bytes, ltPos: i) {
                        if let src, let path = normalizeLocalImagePath(src) {
                            flushText(upTo: i)
                            blocks.append(.image(path: path, alt: alt ?? ""))
                            textStart = next
                        }
                        i = next
                        continue
                    }
                }
                i += 1

            default:
                i += 1
            }
        }

        if blocks.isEmpty {
            return [.paragraph(text)]
        }
        flushText(upTo: len)
        return blocks
    }

    // MARK: - Monotonic O(N) lookahead & byte-level Markdown/HTML scanners

    /// Amortized O(1) forward cursor for finding the next occurrence of a single delimiter byte
    /// (`]`, `)`, `>`). Its internal scan position only ever advances forward, guaranteeing O(N)
    /// total work across the entire input even on adversarial repeated unclosed prefixes.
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

    private static func mayContainImage(_ bytes: [UInt8]) -> Bool {
        findSubslice(bytes[...], needle: [0x21, 0x5B]) != nil
            || containsASCIICaseInsensitive(bytes, needle: [0x3C, 0x69, 0x6D, 0x67])
    }

    private static let htmlCommentOpen: [UInt8] = [0x3C, 0x21, 0x2D, 0x2D] // "<!--"
    private static let htmlCommentClose: [UInt8] = [0x2D, 0x2D, 0x3E]      // "-->"

    private enum MDImageParse {
        case found(alt: String, dest: String, next: Int)
        case notImage
        case noBracketInRest
    }

    private static func parseMarkdownImage(_ bytes: [UInt8], bangPos: Int) -> MDImageParse {
        let len = bytes.count
        var i = bangPos + 2
        let altStart = i
        let scanLimit = min(len, i + maxAltScanBytes)
        var bracketDepth = 1
        var sawAnyClose = false

        while i < scanLimit {
            switch bytes[i] {
            case 0x5C where i + 1 < len: // '\\'
                i += 2
            case 0x5B: // '['
                bracketDepth += 1
                i += 1
            case 0x5D: // ']'
                sawAnyClose = true
                bracketDepth -= 1
                if bracketDepth == 0 {
                    break
                }
                i += 1
            case 0x0A where i + 1 < len && bytes[i + 1] == 0x0A:
                return .notImage
            default:
                i += 1
            }
            if bracketDepth == 0 { break }
        }
        if bracketDepth != 0 {
            if i >= len && !sawAnyClose {
                return .noBracketInRest
            }
            return .notImage
        }
        let altEnd = i
        let openParen = i + 1
        guard openParen < len, bytes[openParen] == 0x28 else { return .notImage } // '('

        var p = skipSpacesAndOneNewline(bytes, from: openParen + 1)
        guard p < len else { return .notImage }

        let rawDestSlice: ArraySlice<UInt8>
        let afterDest: Int
        let destScanLimit = min(len, p + maxPathBytes + 2)
        if bytes[p] == 0x3C { // '<'
            let start = p + 1
            var j = start
            var foundEnd: Int?
            while j < destScanLimit {
                switch bytes[j] {
                case 0x5C where j + 1 < len:
                    j += 2
                case 0x3E: // '>'
                    foundEnd = j
                case 0x0A, 0x0D, 0x3C:
                    return .notImage
                default:
                    j += 1
                }
                if foundEnd != nil { break }
            }
            guard let end = foundEnd else { return .notImage }
            rawDestSlice = bytes[start..<end]
            afterDest = end + 1
        } else {
            let start = p
            var j = start
            var parenDepth = 0
            while j < destScanLimit {
                let b = bytes[j]
                if b == 0x5C, j + 1 < len, isASCIIPunctuation(bytes[j + 1]) {
                    j += 2
                } else if b == 0x28 { // '('
                    parenDepth += 1
                    j += 1
                } else if b == 0x29 { // ')'
                    if parenDepth == 0 { break }
                    parenDepth -= 1
                    j += 1
                } else if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    break
                } else if b < 0x20 || b == 0x7F {
                    return .notImage
                } else {
                    j += 1
                }
            }
            guard parenDepth == 0, j > start else { return .notImage }
            rawDestSlice = bytes[start..<j]
            afterDest = j
        }

        // Optional whitespace + optional title ("...", '...', (...)) + ')'.
        p = skipSpacesAndOneNewline(bytes, from: afterDest)
        guard p < len else { return .notImage }
        if bytes[p] != 0x29 { // ')'
            guard p > afterDest else { return .notImage }
            let closeDelim: UInt8
            switch bytes[p] {
            case 0x22: closeDelim = 0x22 // '"'
            case 0x27: closeDelim = 0x27 // '\''
            case 0x28: closeDelim = 0x29 // '(' -> ')'
            default: return .notImage
            }
            p += 1
            var closed = false
            while p < len {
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
                    return .notImage
                }
                p += 1
            }
            guard closed else { return .notImage }
            p = skipSpacesAndOneNewline(bytes, from: p)
            guard p < len, bytes[p] == 0x29 else { return .notImage }
        }

        let rawDest = String(decoding: rawDestSlice, as: UTF8.self)
        let rawAlt = String(decoding: bytes[altStart..<altEnd], as: UTF8.self)
        let alt = unescapeMarkdownPunctuation(rawAlt).trimmingCharacters(in: .whitespacesAndNewlines)
        return .found(alt: alt, dest: unescapeMarkdownPunctuation(rawDest), next: p + 1)
    }

    private enum HTMLImgParse {
        case found(src: String?, alt: String?, next: Int)
        case notTag
        case noGtInRest
    }

    private static func isImgTagStart(_ bytes: [UInt8], at pos: Int) -> Bool {
        guard pos + 4 < bytes.count, bytes[pos] == 0x3C else { return false } // '<'
        guard equalsASCIICaseInsensitive(bytes[(pos + 1)..<(pos + 4)], [0x69, 0x6D, 0x67]) else { return false } // "img"
        let b = bytes[pos + 4]
        return b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x2F || b == 0x3E
    }

    private static func parseHTMLImgTag(_ bytes: [UInt8], ltPos: Int) -> HTMLImgParse {
        let len = bytes.count
        let scanLimit = min(len, ltPos + maxHTMLTagBytes)
        var i = ltPos + 4
        var src: String?
        var alt: String?
        var sawGt = false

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
                return .found(src: src, alt: alt, next: i + 1)
            }

            let nameStart = i
            while i < scanLimit {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
                    || b == 0x3D || b == 0x3E || b == 0x2F || b == 0x22 || b == 0x27
                {
                    break
                }
                i += 1
            }
            let attrName = bytes[nameStart..<i]
            if attrName.isEmpty {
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
                    if bytes[k] == 0x3E { sawGt = true }
                    if bytes[k] == 0x0A, k + 1 < len, bytes[k + 1] == 0x0A {
                        return .notTag
                    }
                    k += 1
                }
                if k >= scanLimit {
                    return (k >= len && !sawGt) ? .noGtInRest : .notTag
                }
                i = k + 1
                rawValSlice = bytes[valStart..<k]
            } else {
                let valStart = i
                while i < scanLimit {
                    let b = bytes[i]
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

        return (i >= len && !sawGt) ? .noGtInRest : .notTag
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

    private static func unescapeMarkdownPunctuation(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        let bytes = Array(raw.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x5C, i + 1 < bytes.count, isASCIIPunctuation(bytes[i + 1]) {
                out.append(bytes[i + 1])
                i += 2
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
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
            if bytes[i] == 0x26 { // '&'
                let maxSearch = min(bytes.count, i + 1 + 12)
                var semi: Int?
                var j = i + 1
                while j < maxSearch {
                    if bytes[j] == 0x3B { // ';'
                        semi = j
                        break
                    }
                    j += 1
                }
                if let semi {
                    let entity = String(decoding: bytes[(i + 1)..<semi], as: UTF8.self)
                    if let scalar = decodeOneHTMLEntity(entity) {
                        out.append(contentsOf: String(scalar).utf8)
                        i = semi + 1
                        continue
                    }
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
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

    private static func containsASCIICaseInsensitive(_ haystack: [UInt8], needle lowerTarget: [UInt8]) -> Bool {
        let n = lowerTarget.count
        guard n > 0, haystack.count >= n else { return false }
        let limit = haystack.count - n
        for i in 0...limit {
            var matched = true
            for j in 0..<n {
                if toLowerASCII(haystack[i + j]) != lowerTarget[j] {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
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
