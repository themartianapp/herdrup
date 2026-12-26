import XCTest

/// PROBE ONLY (#1496): the typing test after a fresh start, with the fix and with the old
/// behaviour planted.
class GramRedrawProbe: XCTestCase {
    func probe(planted: Bool, rounds: Int) {
        continueAfterFailure = true
        for round in 1...rounds {
            let app = XCUIApplication.reused(mock: "list", environment: planted ? ["HERDR_PROBE_PLANT": "1"] : [:], fresh: true)
            let tab = app.buttons["Gram"].firstMatch
            XCTAssertTrue(tab.exists(within: 10))
            tab.tap()
            XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
            let field = app.textViews["gram-composer-input"]
            XCTAssertTrue(field.exists(within: 5))
            field.tap()
            let probe = app.descendants(matching: .any)["gram-row-renders"].firstMatch
            let rows = { Int(probe.label) ?? -1 }
            let pages = { Int(probe.value as? String ?? "") ?? -1 }
            _ = waitForStable(timeout: 10, interval: 0.6) { rows() }
            let (rowsBefore, pagesBefore) = (rows(), pages())
            field.typeText("abcdefghij")
            Thread.sleep(forTimeInterval: 1.5)
            let (rowsSpent, pagesSpent) = (rows() - rowsBefore, pages() - pagesBefore)
            XCTAssertEqual(field.value as? String, "abcdefghij")
            if rowsSpent > 5 || pagesSpent > 3 || pagesBefore < 1 {
                XCTFail("REDRAW planted \(planted) round \(round) rows \(rowsSpent) pages \(pagesSpent) before \(pagesBefore)")
            }
        }
    }
}

final class GramRedrawOldTests: GramRedrawProbe {
    func testOldBehaviour() { probe(planted: true, rounds: 3) }
}

final class GramRedrawFixTests: GramRedrawProbe {
    func testRound0() { probe(planted: false, rounds: 10) }
    func testRound1() { probe(planted: false, rounds: 10) }
    func testRound2() { probe(planted: false, rounds: 10) }
    func testRound3() { probe(planted: false, rounds: 10) }
    func testRound4() { probe(planted: false, rounds: 10) }
    func testRound5() { probe(planted: false, rounds: 10) }
    func testRound6() { probe(planted: false, rounds: 10) }
    func testRound7() { probe(planted: false, rounds: 10) }
    func testRound8() { probe(planted: false, rounds: 10) }
    func testRound9() { probe(planted: false, rounds: 10) }
}
