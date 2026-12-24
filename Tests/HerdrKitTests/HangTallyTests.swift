import XCTest
@testable import HerdrKit

final class HangTallyTests: XCTestCase {
    func testNamesTheValuesThatChanged() {
        var tally = HangTally()
        for width in 0..<4 {
            tally.add(view: "composer", id: "w1:p1", values: [("text", 7), ("width", width)])
        }
        tally.add(view: "composer", id: "w1:p1", values: [("text", 7), ("width", 3)])
        XCTAssertEqual(tally.summary(seconds: 4),
                       "hang 4s, 5 redraws: composer(width) 3; composer(first) 1; composer(other) 1")
    }

    func testTwoViewsOfOneTypeAreNotComparedWithEachOther() {
        var tally = HangTally()
        for _ in 0..<3 {
            tally.add(view: "page", id: "a", values: [("height", 1)])
            tally.add(view: "page", id: "b", values: [("height", 2)])
        }
        XCTAssertEqual(tally.summary(seconds: 4), "hang 4s, 6 redraws: page(other) 4; page(first) 2")
        XCTAssertEqual(HangTally().summary(seconds: 5), "hang 5s, 0 redraws")
    }

    /// Seeded boundary shapes: the text always fits a report and never cuts an entry.
    func testTheSummaryAlwaysFitsAReport() {
        var seed: UInt64 = 0x5eed
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        for _ in 0..<300 {
            var tally = HangTally()
            for _ in 0..<next(120) {
                let values = (0..<next(12)).map { (name: String(repeating: "n", count: 1 + next(40)) + "\($0)", hash: next(3)) }
                tally.add(view: "view\(next(9))", id: "\(next(4))", values: values)
            }
            let text = tally.summary(seconds: next(100))
            XCTAssertLessThanOrEqual(text.utf8.count, HangTally.maxLength)
            XCTAssertTrue(text.utf8.allSatisfy { $0 >= 0x20 && $0 <= 0x7e })
            XCTAssertTrue(text.last?.isNumber == true || text.hasSuffix("redraws"), text)
        }
    }
}
