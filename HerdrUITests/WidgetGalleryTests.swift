import XCTest

/// Screenshots the Live Activity layout so it can be LOOKED at.
///
/// XCUITest cannot query a Live Activity's views, which is why three rounds of this design
/// shipped judged only by arithmetic and two came back wrong from the owner's phone.
/// `ScreenshotMock.widgets` renders the widget's own views — same file, same private
/// types — in Light Mode and Dark Mode on a material standing in for the system glass; this
/// captures them as attachments, which CI keeps in the result bundle. The stand-in missed
/// what build 1.3.36 showed on a device (an opaque card instead of glass), so the test also
/// photographs a REAL activity, started by the mock, in Notification Center, which shows
/// Lock Screen activities on the system's own surface.
///
/// It asserts almost nothing on purpose: its product is the image. The one assertion is
/// that the gallery rendered at all, so a crash or an empty screen cannot pass as a
/// receipt.
final class WidgetGalleryTests: XCTestCase {
    func testCaptureLiveActivityLayouts() {
        let app = XCUIApplication.launched(mock: "widgets")

        XCTAssertTrue(app.scrollViews.firstMatch.exists(within: 20),
                      "the gallery must render before anything is captured")
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(identifier: "live-activity-open").firstMatch.exists(within: 10),
                      "the card's action must render, not just the gallery container")

        // Whether the real activity started (or why not), so an empty Lock Screen shot says why.
        let outcome = app.staticTexts.matching(identifier: "widget-activity-outcome").firstMatch
        let settled = NSPredicate(format: "label != %@", "activity: …")
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: settled, object: outcome)], timeout: 10)
        let report = XCTAttachment(string: outcome.exists ? outcome.label : "activity: no outcome shown")
        report.name = "widget-activity-outcome"
        report.lifetime = .keepAlways
        add(report)

        // Kept (all sleeps here): the product is the image. The widgets' timers and the scroll's
        // deceleration have no element condition marking them settled for a screenshot.
        Thread.sleep(forTimeInterval: 1.5)
        attach(XCUIScreen.main.screenshot(), "widget-gallery-top")

        app.swipeUp()
        Thread.sleep(forTimeInterval: 1.0)
        attach(XCUIScreen.main.screenshot(), "widget-gallery-middle")

        app.swipeUp()
        Thread.sleep(forTimeInterval: 1.0)
        attach(XCUIScreen.main.screenshot(), "widget-gallery-bottom")

        for index in 0..<8 {
            app.swipeUp()
            Thread.sleep(forTimeInterval: 0.8)
            attach(XCUIScreen.main.screenshot(), "widget-gallery-scroll-\(index)")
        }

        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // From the top-left edge: Notification Center on iPhone and iPad alike.
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.002))
            .press(forDuration: 0.1,
                   thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.75)))
        Thread.sleep(forTimeInterval: 2.0)
        // A fresh simulator shows iOS's first-time "Allow Live Activities from herdrup?" inside
        // the card, and iOS draws that prompt on solid black, not the glass. Kept as its own
        // shot, then allowed, so the next shot is the card as an allowed app shows it.
        let allow = springboard.buttons["Allow"]
        if allow.exists(within: 2) {
            attach(XCUIScreen.main.screenshot(), "widget-lockscreen-permission")
            allow.tap()
            Thread.sleep(forTimeInterval: 2.0)
        }
        attach(XCUIScreen.main.screenshot(), "widget-lockscreen-real")
        springboard.swipeUp()

        // End the real activity so no later test runs under its banner or island.
        _ = XCUIApplication.launched(mock: "widgets", environment: ["HERDR_WIDGET_ACTIVITY": "end"])
        Thread.sleep(forTimeInterval: 1.0)
    }
}
