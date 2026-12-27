import XCTest

/// The Chat mockups' four screens (iPhone/iPad × own/shared), for the visual comparison.
///
/// Capture only: it asserts that each screen is drawn and then attaches it. It runs in the
/// on-demand `captures` shard (`.macserve.json`), never in a PR shard; collect the
/// attachments from its result bundle.
final class ChatScreenshotTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// The fixture with a steady caret. Not still (`HERDR_MOCK_STILL`), so the iPad sidebar
    /// shows keephair working as in the mockup.
    private func launch(_ mock: String, _ environment: [String: String] = [:]) -> XCUIApplication {
        XCUIApplication.launched(mock: mock, environment: ["HERDR_STEADY_CARET": "1"]
            .merging(environment) { _, new in new })
    }

    func testScreenshotOwnChat() {
        let app = launch("chatview")
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let ask = app.descendants(matching: .any)["chat-ask"]
        XCTAssertTrue(ask.exists(within: 10))
        ask.waitForSettledFrame()
        attach(app, "shot-own")
    }

    /// The guest's host also offers Gram: its tab and unread badge are in the mockup.
    func testScreenshotSharedChat() {
        let app = launch("guestchat", ["HERDR_MOCK_GUEST_FEATURES": "gram"])
        let option = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(option.exists(within: 15))
        option.waitForSettledFrame()
        attach(app, "shot-guest")
    }

    /// Step 2 side panel with a report open and floating bottom controls (v2-A.png).
    func testScreenshotSidePanelReport() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "report"])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let panel = app.descendants(matching: .any)["chat-tools-panel"].firstMatch
        XCTAssertTrue(panel.exists(within: 10))
        panel.waitForSettledFrame()
        attach(app, "shot-side-panel-report")
    }

    /// Step 2 side panel "Made in this chat" start page (v2-H.png).
    func testScreenshotSidePanelStartPage() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "start"])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let startPage = app.descendants(matching: .any)["side-panel-start-page"].firstMatch
        XCTAssertTrue(startPage.exists(within: 10))
        startPage.waitForSettledFrame()
        attach(app, "shot-side-panel-start")
    }

    /// Step 4 live browser inside the side panel (v2-W.png).
    func testScreenshotSidePanelBrowser() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "browser"])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let browser = app.descendants(matching: .any)["live-browser-view"].firstMatch
        XCTAssertTrue(browser.exists(within: 10))
        browser.waitForSettledFrame()
        attach(app, "shot-side-panel-browser")
    }

    /// Step 4 live browser with Comment mode popover open (v2-W.png).
    func testScreenshotSidePanelBrowserComment() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "browser-comment"])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let popover = app.descendants(matching: .any)["comment-popover"].firstMatch
        XCTAssertTrue(popover.exists(within: 10))
        popover.waitForSettledFrame()
        attach(app, "shot-side-panel-browser-comment")
    }
}
