import XCTest

/// Captures BEFORE screenshots on `main` for the first-use review:
/// - the current first screen (`mock: "onboarding"`)
/// - what a user with ordinary herdr sees today (`mock: "fork-notice"` and `HERDR_MOCK_LIST_FAIL=incompatible`)
final class FirstUseBeforeTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    func testFirstScreenBefore() {
        let app = XCUIApplication.launched(mock: "onboarding")
        XCTAssertTrue(
            app.descendants(matching: .any)["pairing-prerequisite-tailscale"].exists(within: 10),
            "old first screen should show Tailscale prerequisite"
        )
        attach(app, "before-01-first-screen")

        app.swipeUp()
        Thread.sleep(forTimeInterval: 0.4)
        attach(app, "before-02-first-screen-scrolled")
    }

    func testOrdinaryHerdrBefore() {
        let noticeApp = XCUIApplication.launched(mock: "fork-notice")
        XCTAssertTrue(
            noticeApp.buttons["Copy command: herdr server stop"].exists(within: 10),
            "fork notice should show restart commands"
        )
        attach(noticeApp, "before-01-fork-notice")

        let incompatibleApp = XCUIApplication.launched(
            mock: "cachedhome",
            environment: [
                "HERDR_MOCK_LIST_DELAY": "1",
                "HERDR_MOCK_LIST_FAIL": "incompatible",
            ]
        )
        XCTAssertTrue(
            incompatibleApp.staticTexts["herdr here is too old"].exists(within: 10),
            "incompatible daemon should show install guidance"
        )
        attach(incompatibleApp, "before-02-incompatible-guidance")
    }
}
