import Foundation

/// The part of a source file a code view can draw. One text view holding a line hundreds
/// of thousands of characters wide (an HTML file with an inline `data:` image) or tens of
/// thousands of lines draws nothing at all, so long lines and very long files are cut with
/// a visible marker. Copy still takes the whole file.
public struct SourceDisplayText: Equatable, Sendable {
    public static let lineLimit = 2_000
    public static let maxLines = 5_000

    public let text: String
    public let shortenedLines: Int
    public let hiddenLines: Int

    public var isShortened: Bool { shortenedLines > 0 || hiddenLines > 0 }

    public init(_ source: String, lineLimit: Int = SourceDisplayText.lineLimit,
                maxLines: Int = SourceDisplayText.maxLines) {
        var out = ""
        var shortened = 0
        var lineCount = 0
        var hidden = 0
        // Split on "\n" only: "\r\n" stays a single character in Swift, so it never splits.
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            if lineCount == maxLines {
                hidden += 1
                continue
            }
            if lineCount > 0 { out += "\n" }
            lineCount += 1
            if line.count > lineLimit {
                shortened += 1
                let rest = line.count - lineLimit
                out += line.prefix(lineLimit)
                out += " … \(rest.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))) more characters"
            } else {
                out += line
            }
        }
        if hidden > 0 {
            out += "\n… \(hidden.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))) more lines"
        }
        text = out
        shortenedLines = shortened
        hiddenLines = hidden
    }
}
