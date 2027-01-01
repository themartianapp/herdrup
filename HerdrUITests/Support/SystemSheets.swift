import XCTest

extension XCUIApplication {
    private var shareSheet: XCUIElement { otherElements["ActivityListView"].firstMatch }

    /// Whether the system Share sheet is really on screen within `timeout`.
    ///
    /// EXISTING IS NOT ENOUGH: the sheet is in the accessibility tree before it is drawn. The
    /// first run of the step checks passed on that and its pictures show no sheet.
    func shareSheetIsShown(within timeout: TimeInterval) -> Bool {
        let content = cells["shareCell"].firstMatch
        let shown = poll(timeout, every: 0.2) {
            shareSheet.exists && (content.isHittableOnScreen || shareSheet.isHittableOnScreen)
        }
        if shown { shareSheet.waitForSettledFrame() }
        return shown
    }

    /// Closes the Share sheet with its Close button, or with a tap outside where the system
    /// shows none. Returns whether it went away: left open, it covers the app's own controls.
    func closeShareSheet() -> Bool {
        let close = buttons["Close"].firstMatch
        if close.isHittableOnScreen {
            close.tap()
        } else {
            coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.06)).tap()
        }
        return shareSheet.gone(within: 6)
    }
}
