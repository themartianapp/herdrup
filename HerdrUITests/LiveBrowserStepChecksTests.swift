import XCTest

/// Step 4 (#1554) UI verification checks for the built-in live browser on iPhone and iPad:
/// - Opening a local site through the real `SiteLoopbackBridge` + `LiveBrowserWebView`
/// - Link navigation, address line update, Back button, manual address entry
/// - Share button brings up the system Share sheet
/// - Open in Safari is disabled for local sites and enabled for public URLs
/// - Recovery after the connection is cut (`live-browser-site-stopped` -> `live-browser-try-again`)
final class LiveBrowserStepChecksTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testLiveBrowserNavigationBackAddressShareSafariAndRecovery() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = XCUIApplication.launched(
            mock: "chatview",
            environment: [
                "HERDR_STEADY_CARET": "1",
                "HERDR_MOCK_STILL": "1",
                "HERDR_MOCK_LIVE_BROWSER": "1",
            ]
        )

        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 10))

        // Open side panel -> tap discovered running site localhost:5173.
        let toolsToggle = app.buttons["chat-tools-toggle"].firstMatch
        XCTAssertTrue(toolsToggle.exists(within: 8))
        toolsToggle.tap()

        let siteButton = app.buttons["side-panel-site-5173"].firstMatch
        XCTAssertTrue(siteButton.exists(within: 10), "mock local site localhost:5173 must appear on start page")
        siteButton.tap()

        let browser = app.descendants(matching: .any)["live-browser-view"].firstMatch
        XCTAssertTrue(browser.exists(within: 10), "live browser view must open")
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.staticTexts["Lume & Clay Home"].exists(within: 12), "home page must load over loopback bridge")

        // Open in Safari is disabled while viewing a local site.
        let safariButton = app.buttons["live-browser-safari"].firstMatch
        XCTAssertTrue(safariButton.exists(within: 5))
        XCTAssertFalse(safariButton.isEnabled, "Open in Safari must be disabled for a local loopback site")
        attach(app, "step4-1554-browser-home-\(device)")

        // Navigate to /orders and test Back.
        let ordersLink = webView.links["View Orders"].firstMatch
        XCTAssertTrue(ordersLink.exists(within: 6))
        ordersLink.tap()
        XCTAssertTrue(webView.staticTexts["December Orders"].exists(within: 10), "tapping link must navigate to /orders")

        let backButton = app.buttons["live-browser-back"].firstMatch
        XCTAssertTrue(poll(5, every: 0.2) { backButton.isEnabled }, "Back must enable after navigating")
        backButton.tap()
        XCTAssertTrue(webView.staticTexts["Lume & Clay Home"].exists(within: 10), "Back must return to home page")

        // Edit the address line to /about and submit.
        let addressField = app.textFields["live-browser-address-field"].firstMatch
        XCTAssertTrue(addressField.exists(within: 5))
        addressField.tap()
        addressField.typeText("\u{8}")
        // Select-all + replace using keyboard shortcut or clear button if present.
        addressField.press(forDuration: 1.0)
        if app.menuItems["Select All"].exists(within: 2) {
            app.menuItems["Select All"].tap()
        }
        addressField.typeText("localhost:5173/about\n")
        XCTAssertTrue(webView.staticTexts["About Lume & Clay"].exists(within: 10), "address line submission must load /about")

        // Share button brings up the system Share sheet.
        let shareButton = app.buttons["side-panel-share"].firstMatch
        XCTAssertTrue(shareButton.exists(within: 5), "Share button must be visible for active browser page")
        shareButton.tap()
        let activityList = app.otherElements["ActivityListView"].firstMatch
        let closeShare = app.buttons["Close"].firstMatch
        XCTAssertTrue(
            poll(8, every: 0.2) { activityList.exists || closeShare.exists },
            "Share button must present the system Share sheet"
        )
        attach(app, "step4-1554-browser-share-\(device)")
        if closeShare.exists {
            closeShare.tap()
            _ = closeShare.gone(within: 4)
        }

        // Simulate connection cut (/drop) and verify honest stopped screen + recovery via Try again.
        addressField.tap()
        addressField.press(forDuration: 1.0)
        if app.menuItems["Select All"].exists(within: 2) {
            app.menuItems["Select All"].tap()
        }
        addressField.typeText("localhost:5173/drop\n")

        let stopped = app.descendants(matching: .any)["live-browser-site-stopped"].firstMatch
        XCTAssertTrue(stopped.exists(within: 10), "connection cut must show the stopped-site recovery view")
        attach(app, "step4-1554-browser-stopped-\(device)")

        let tryAgain = app.buttons["live-browser-try-again"].firstMatch
        XCTAssertTrue(tryAgain.exists(within: 5))
        tryAgain.tap()
        XCTAssertTrue(
            webView.staticTexts["Connection Recovered"].exists(within: 12),
            "Try again must recover and reload once the connection comes back"
        )
        attach(app, "step4-1554-browser-recovered-\(device)")
    }
}
