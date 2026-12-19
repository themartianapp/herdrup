import Foundation

/// The part of a source file a code view can draw. One text view holding a line hundreds
/// of thousands of characters wide (an HTML file with an inline `data:` image) or tens of
/// thousands of lines draws nothing at all, so long lines and very long files are cut with
/// a visible marker. Copy still takes the whole file.
public struct SourceDisplayText: Sendable {
    public static let lineLimit = 2_000
    public static let maxLines = 5_000

    public let text: String

    /// Lines end at "\n", "\r\n" or a lone "\r"; each separator is kept as written, so a file
    /// that needs no cut comes back byte for byte. A newline at the very end closes the last
    /// line rather than starting an empty one.
    public init(_ source: String, lineLimit: Int = SourceDisplayText.lineLimit,
                maxLines: Int = SourceDisplayText.maxLines) {
        let utf8 = source.utf8
        // A whole file shorter than one line's limit can hold neither a cut line nor more
        // lines than the cap allows when the cap is at least the limit.
        if utf8.count <= lineLimit && maxLines >= lineLimit {
            text = source
            return
        }
        var out = ""
        var lineCount = 0
        var lineStart = utf8.startIndex
        var index = lineStart
        while lineStart < utf8.endIndex {
            // Find the end of this line and of its separator, in bytes: both ASCII, so
            // every boundary found here is also a Character boundary.
            var lineEnd = utf8.endIndex
            var next = utf8.endIndex
            while index < utf8.endIndex {
                let byte = utf8[index]
                if byte == 0x0A || byte == 0x0D {
                    lineEnd = index
                    next = utf8.index(after: index)
                    if byte == 0x0D, next < utf8.endIndex, utf8[next] == 0x0A {
                        next = utf8.index(after: next)
                    }
                    break
                }
                utf8.formIndex(after: &index)
            }
            if lineCount == maxLines {
                // Count what is left instead of drawing it: this line, the one starting at
                // `next` if any, and one more after every later separator that is not last.
                var hidden = next < utf8.endIndex ? 2 : 1
                var rest = next
                while rest < utf8.endIndex {
                    let byte = utf8[rest]
                    utf8.formIndex(after: &rest)
                    if byte == 0x0A || (byte == 0x0D && (rest == utf8.endIndex || utf8[rest] != 0x0A)) {
                        if rest < utf8.endIndex { hidden += 1 }
                    }
                }
                // The last kept line's separator already ends `out`.
                out += Self.marker(hidden, "line")
                break
            }
            lineCount += 1
            let line = source[lineStart..<lineEnd]
            // Characters never outnumber bytes, so only a line with more bytes than the
            // limit needs counting.
            let total = line.utf8.count > lineLimit ? line.count : 0
            if total > lineLimit {
                out += line.prefix(lineLimit)
                out += " " + Self.marker(total - lineLimit, "character")
            } else {
                out += line
            }
            out += source[lineEnd..<next]
            lineStart = next
            index = next
        }
        text = out
    }

    private static func marker(_ count: Int, _ noun: String) -> String {
        let number = count.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
        return "… \(number) more \(noun)\(count == 1 ? "" : "s")"
    }
}
