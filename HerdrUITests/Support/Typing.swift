import XCTest

extension XCUIElement {
    /// Focuses the field, deletes what it holds, and types `text`.
    func clearAndType(_ text: String) {
        tap()
        if let current = value as? String, !current.isEmpty {
            typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        typeText(text)
    }

    /// Types `text` into this focused composer and checks that the page around it did not redraw
    /// with each letter (`countsPageRenders`): that redraws its messages too, and typing lags.
    /// A page may redraw now and then by itself, so half as many redraws as letters is allowed.
    func typeRedrawingOnlyTheComposer(_ text: String, in app: XCUIApplication,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let probe = app.descendants(matching: .any)["composer-page-renders"].firstMatch
        XCTAssertTrue(probe.exists(within: 5), "the page counts its redraws", file: file, line: line)
        let count = { Int(probe.label) ?? -1 }
        let before = waitForStable(timeout: 5, interval: 0.6, count).value
        XCTAssertGreaterThan(before, 0, "the page was drawn", file: file, line: line)
        typeText(text)
        let redraws = waitForStable(timeout: 5, interval: 0.6, count).value - before
        XCTAssertLessThanOrEqual(redraws, text.count / 2,
                                 "typing \(text.count) letters redrew the page \(redraws) times", file: file, line: line)
    }
}
