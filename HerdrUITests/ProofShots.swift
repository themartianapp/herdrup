import XCTest

final class ProofShots: XCTestCase {
    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testShots() {
        var app = XCUIApplication.launched(mock: "promptlog")
        let clock = app.buttons["prompt-log-button"]
        XCTAssertTrue(clock.exists(within: 12))
        clock.tap()
        let earlier = app.buttons["prompt-log-earlier"]
        XCTAssertTrue(earlier.exists(within: 6))
        earlier.tap()
        app.scrollViews["prompt-log-scroll"].swipeUp()
        app.scrollViews["prompt-log-scroll"].swipeUp()
        shot(app, "proof-stopped-row")

        app = XCUIApplication.launched(mock: "chatview")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.exists(within: 10))
        settings.tap()
        let picker = app.buttons["settings-omp-opens-in"]
        XCTAssertTrue(picker.exists(within: 6))
        for _ in 0..<4 where !picker.isHittable { app.swipeUp(velocity: .slow) }
        shot(app, "proof-settings")
    }
}
