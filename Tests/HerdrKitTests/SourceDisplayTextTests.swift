import XCTest
@testable import HerdrKit

final class SourceDisplayTextTests: XCTestCase {
    func testShortFileIsUnchanged() {
        let source = "<html>\n  <body>héllo</body>\n</html>\n"
        let display = SourceDisplayText(source)
        XCTAssertEqual(display.text, source)
        XCTAssertFalse(display.isShortened)
    }

    func testInlineDataImageLineIsCutWithMarker() {
        let image = "<img src=\"data:image/png;base64," + String(repeating: "A", count: 600_000) + "\">"
        let source = "<p>before</p>\n" + image + "\n<p>after</p>"
        let display = SourceDisplayText(source, lineLimit: 2_000)
        let lines = display.text.split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[0], "<p>before</p>")
        XCTAssertTrue(lines[1].hasPrefix(String(image.prefix(2_000))))
        XCTAssertTrue(lines[1].hasSuffix(" … \((image.count - 2_000).formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))) more characters"))
        XCTAssertLessThan(lines[1].count, 2_100)
        XCTAssertEqual(lines[2], "<p>after</p>")
        XCTAssertEqual(display.shortenedLines, 1)
    }

    func testVeryLongFileKeepsFirstLinesAndCountsTheRest() {
        let source = (1...12).map { "line \($0)" }.joined(separator: "\n")
        let display = SourceDisplayText(source, maxLines: 10)
        XCTAssertEqual(display.text, (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n… 2 more lines")
        XCTAssertEqual(display.hiddenLines, 2)
    }

    /// Seeded boundaries: every kept line is at most the limit plus its marker, the line count
    /// never exceeds the cap plus one marker line, and untouched input round-trips exactly.
    func testSeededBoundaries() {
        var rng = SplitMix64(seed: 0x5EED_C0DE)
        let alphabet = Array("ab<>/=\" \t\r\n\nñ😀")
        for _ in 0..<300 {
            let length = Int(rng.next() % 400)
            let source = String((0..<length).map { _ in alphabet[Int(rng.next() % UInt64(alphabet.count))] })
            let limit = 1 + Int(rng.next() % 40)
            let cap = 1 + Int(rng.next() % 30)
            let display = SourceDisplayText(source, lineLimit: limit, maxLines: cap)
            let inputLines = source.split(separator: "\n", omittingEmptySubsequences: false)
            let outLines = display.text.split(separator: "\n", omittingEmptySubsequences: false)
            XCTAssertLessThanOrEqual(outLines.count, cap + 1)
            for line in outLines.prefix(cap) {
                XCTAssertLessThanOrEqual(line.count, limit + " … 999 more characters".count)
            }
            if inputLines.count <= cap && inputLines.allSatisfy({ $0.count <= limit }) {
                XCTAssertEqual(display.text, source)
                XCTAssertFalse(display.isShortened)
            } else {
                XCTAssertTrue(display.isShortened)
            }
        }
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
