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
        let pdf = app.descendants(matching: .any)["chat-file-pdf-view"].firstMatch
        XCTAssertTrue(pdf.exists(within: 10), "the report must finish loading in PDFKit")
        pdf.waitForSettledFrame()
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

    /// Waits for the live browser fixture page (`SidePanelFixture.browserShopHTML`) to finish
    /// loading and render real DOM content so screenshots never capture a blank white canvas.
    private func waitForBrowserFixtureContent(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.exists(within: 10), "live browser web view must exist", file: file, line: line)
        let brand = webView.staticTexts["Lume & Clay"].firstMatch
        XCTAssertTrue(brand.exists(within: 15), "browser fixture page must render Lume & Clay heading", file: file, line: line)
        let orderButton = webView.buttons["Order button"].firstMatch
        XCTAssertTrue(orderButton.exists(within: 10), "browser fixture page must render Order button", file: file, line: line)
        pollLabel(app, "live-browser-reload", "browser must finish loading before screenshot", timeout: 10, file: file, line: line) {
            $0 == "Reload"
        }
    }

    /// Step 4 live browser inside the side panel (v2-W.png).
    func testScreenshotSidePanelBrowser() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "browser"])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let browser = app.descendants(matching: .any)["live-browser-view"].firstMatch
        XCTAssertTrue(browser.exists(within: 10))
        waitForBrowserFixtureContent(in: app)
        browser.waitForSettledFrame()
        attach(app, "shot-side-panel-browser")
    }

    /// Step 4 live browser with Comment mode popover open (v2-W.png).
    func testScreenshotSidePanelBrowserComment() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "browser-comment"])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        let browser = app.descendants(matching: .any)["live-browser-view"].firstMatch
        XCTAssertTrue(browser.exists(within: 10))
        waitForBrowserFixtureContent(in: app)
        let popover = app.descendants(matching: .any)["comment-popover"].firstMatch
        XCTAssertTrue(popover.exists(within: 10))
        // Guard against iOS Simulator's QuickPath keyboard tutorial obscuring the comment popover.
        let tutorialContinue = app.buttons["Continue"].firstMatch
        if tutorialContinue.exists && app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Speed up your typing")).firstMatch.exists {
            tutorialContinue.tap()
        }
        XCTAssertFalse(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Speed up your typing")).firstMatch.exists,
            "keyboard tutorial must not cover the comment popover"
        )
        XCTAssertTrue(popover.waitForHittable(timeout: 5), "comment popover must be unobstructed")
        XCTAssertTrue(app.buttons["comment-popover-send"].waitForHittable(timeout: 5), "Send button must be reachable")
        popover.waitForSettledFrame()
        attach(app, "shot-side-panel-browser-comment")
    }
}
