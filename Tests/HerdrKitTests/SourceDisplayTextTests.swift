import XCTest
@testable import HerdrKit

final class SourceDisplayTextTests: XCTestCase {
    func testShortFileIsUnchanged() {
        let source = "<html>\n  <body>héllo</body>\n</html>\n"
        XCTAssertEqual(SourceDisplayText(source).text, source)
    }

    func testInlineDataImageLineIsCutWithMarker() {
        let image = "<img src=\"data:image/png;base64," + String(repeating: "A", count: 600_000) + "\">"
        let source = "<p>before</p>\n" + image + "\n<p>after</p>"
        let text = SourceDisplayText(source, lineLimit: 2_000).text
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "<p>before</p>")
        let rest = (image.count - 2_000).formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
        XCTAssertEqual(lines[1], image.prefix(2_000) + " … \(rest) more characters")
        XCTAssertEqual(lines[2], "<p>after</p>")
    }

    func testVeryLongFileKeepsFirstLinesAndCountsTheRest() {
        let source = (1...12).map { "line \($0)" }.joined(separator: "\n")
        let text = SourceDisplayText(source, maxLines: 10).text
        XCTAssertEqual(text, (1...10).map { "line \($0)\n" }.joined() + "… 2 more lines")
    }

    /// "\r\n" is one Character in Swift; a CRLF file must still be cut per line, not read as
    /// one long line and cut after its first lineLimit characters.
    func testCRLFFileIsSplitIntoLines() {
        let lines = (1...3_000).map { "let value\($0) = \($0)" }
        let source = lines.joined(separator: "\r\n") + "\r\n"
        XCTAssertEqual(SourceDisplayText(source).text, source)

        let capped = SourceDisplayText(source, maxLines: 2).text
        XCTAssertEqual(capped, "let value1 = 1\r\nlet value2 = 2\r\n… 2,998 more lines")

        let lone = "a\rbb\rccc"
        XCTAssertEqual(SourceDisplayText(lone, lineLimit: 2, maxLines: 2).text, "a\rbb\r… 1 more line")
    }

    /// A newline at the end closes the last line; it is not one more hidden line.
    func testTrailingNewlineIsNotCountedAsALine() {
        let exact = (1...5).map { "l\($0)\n" }.joined()
        XCTAssertEqual(SourceDisplayText(exact, lineLimit: 10, maxLines: 5).text, exact)
        XCTAssertEqual(SourceDisplayText(exact, lineLimit: 10, maxLines: 4).text, "l1\nl2\nl3\nl4\n… 1 more line")
        XCTAssertEqual(SourceDisplayText("ab\n", lineLimit: 1, maxLines: 5).text, "a … 1 more character\n")
    }

    /// Seeded boundaries against a reference split on Characters: every kept line is at most the
    /// limit plus its marker, the line count never exceeds the cap plus one marker line, a
    /// source within both limits comes back exactly, and one beyond them never does.
    func testSeededBoundaries() {
        var rng = SplitMix64(seed: 0x5EED_C0DE)
        let alphabet: [Character] = ["a", "b", "<", ">", "/", "=", "\"", " ", "\t", "\r", "\n", "\n", "\r\n", "ñ", "😀"]
        for _ in 0..<400 {
            let length = Int(rng.next() % 400)
            let source = String((0..<length).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] })
            let limit = 1 + Int(rng.next() % 40)
            let cap = 1 + Int(rng.next() % 30)
            let text = SourceDisplayText(source, lineLimit: limit, maxLines: cap).text
            let inputLines = Self.lines(source)
            let outLines = Self.lines(text)
            XCTAssertLessThanOrEqual(outLines.count, cap + 1)
            for line in outLines.prefix(cap) {
                XCTAssertLessThanOrEqual(line.count, limit + " … 999 more characters".count)
            }
            if inputLines.count <= cap && inputLines.allSatisfy({ $0.count <= limit }) {
                XCTAssertEqual(text, source)
            } else {
                XCTAssertNotEqual(text, source)
                if inputLines.count > cap {
                    XCTAssertEqual(outLines.last, "… \(inputLines.count - cap) more line\(inputLines.count - cap == 1 ? "" : "s")")
                }
            }
        }
    }

    private static func lines(_ text: String) -> [Substring] {
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        if lines.last == "" { lines.removeLast() }
        return lines
    }
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
