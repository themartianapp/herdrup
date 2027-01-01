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

    /// Closes the Share sheet as a person does, and returns whether it went away: left open, it
    /// covers the app's own controls. iOS 27 shows it in two shapes:
    ///   - a full-height sheet (our own `.sheet`) with a round X. The X is drawn at once, but
    ///     it reaches the accessibility tree only with the sheet's content, so it is waited for;
    ///   - a popover (`ShareLink`, on iPhone too) without an X, closed by a tap beside it.
    /// The X is found by the system's identifier: the app's panels have a "Close" of their own.
    func closeShareSheet() -> Bool {
        let close = buttons["header.closeButton"].firstMatch
        if let outside = pointOutsideShareSheet(), !close.isHittableOnScreen {
            outside.tap()
        } else {
            guard close.waitForHittable(timeout: 12) else { return false }
            close.tap()
        }
        return shareSheet.gone(within: 6)
    }

    /// The middle of the widest free strip above or beside the Share sheet; nil when it leaves none.
    /// THE STATUS BAR IS NOT OUTSIDE: taps at y = 52 on an iPhone 18 Pro left both shapes open
    /// (j_81edc7e2), so the strip above the sheet starts below it.
    private func pointOutsideShareSheet() -> XCUICoordinate? {
        guard let sheet = shareSheet.frameOnScreen else { return nil }
        let window = frame
        let area = CGRect(x: window.minX, y: window.minY + 70, width: window.width, height: window.height - 70)
        let strips: [(size: CGFloat, point: CGPoint)] = [
            (sheet.minY - area.minY, CGPoint(x: area.midX, y: (area.minY + sheet.minY) / 2)),
            (sheet.minX - area.minX, CGPoint(x: (area.minX + sheet.minX) / 2, y: area.midY)),
            (area.maxX - sheet.maxX, CGPoint(x: (area.maxX + sheet.maxX) / 2, y: area.midY)),
        ]
        guard let widest = strips.max(by: { $0.size < $1.size }), widest.size >= 60 else { return nil }
        return coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: widest.point.x - window.minX, dy: widest.point.y - window.minY))
    }
}
