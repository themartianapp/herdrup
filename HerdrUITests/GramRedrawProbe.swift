import XCTest

/// PROBE ONLY (#1496): typing in the Gram composer after a fresh start, ten rounds a test.
class GramRedrawProbe: XCTestCase {
    func probe(stable: Bool) {
        continueAfterFailure = true
        for round in 1...10 {
            let app = XCUIApplication.reused(mock: "list", environment: stable ? ["HERDR_PROBE_STABLE": "1"] : [:], fresh: true)
            let tab = app.buttons["Gram"].firstMatch
            XCTAssertTrue(tab.exists(within: 10))
            tab.tap()
            XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
            let field = app.textViews["gram-composer-input"]
            XCTAssertTrue(field.exists(within: 5))
            field.tap()
            let before = waitForStable(timeout: 10, interval: 0.6) { self.renders(app) }.value
            field.typeText("abcdefghij")
            Thread.sleep(forTimeInterval: 1.5)
            let spent = renders(app) - before
            guard spent > 5 || round == 10 else { continue }
            let trace = app.descendants(matching: .any)["gram-row-renders"].firstMatch.value as? String ?? "no trace"
            guard spent > 5 else {
                let healthy = XCTAttachment(string: "HEALTHY stable \(stable) spent \(spent)\n\(trace)")
                healthy.lifetime = .keepAlways
                add(healthy)
                continue
            }
            XCTFail("REDRAW stable \(stable) round \(round) before \(before) spent \(spent)\n\(trace)")
        }
    }

    private func renders(_ app: XCUIApplication) -> Int {
        Int(app.descendants(matching: .any)["gram-row-renders"].firstMatch.label) ?? -1
    }
}

final class GramRedrawATests: GramRedrawProbe {
    func testRound00() { probe(stable: false) }
    func testRound01() { probe(stable: false) }
    func testRound02() { probe(stable: false) }
    func testRound03() { probe(stable: false) }
    func testRound04() { probe(stable: false) }
    func testRound05() { probe(stable: false) }
    func testRound06() { probe(stable: false) }
    func testRound07() { probe(stable: false) }
    func testRound08() { probe(stable: false) }
    func testRound09() { probe(stable: false) }
    func testRound10() { probe(stable: false) }
    func testRound11() { probe(stable: false) }
    func testRound12() { probe(stable: false) }
    func testRound13() { probe(stable: false) }
    func testRound14() { probe(stable: false) }
}

final class GramRedrawBTests: GramRedrawProbe {
    func testRound00() { probe(stable: true) }
    func testRound01() { probe(stable: true) }
    func testRound02() { probe(stable: true) }
    func testRound03() { probe(stable: true) }
    func testRound04() { probe(stable: true) }
    func testRound05() { probe(stable: true) }
    func testRound06() { probe(stable: true) }
    func testRound07() { probe(stable: true) }
    func testRound08() { probe(stable: true) }
    func testRound09() { probe(stable: true) }
    func testRound10() { probe(stable: true) }
    func testRound11() { probe(stable: true) }
    func testRound12() { probe(stable: true) }
    func testRound13() { probe(stable: true) }
    func testRound14() { probe(stable: true) }
}
