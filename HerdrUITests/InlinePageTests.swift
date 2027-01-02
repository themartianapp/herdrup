import UIKit
import XCTest

/// Verifies "Show here" / "Hide" for interactive agent pages inside chat replies on iPhone and iPad.
final class InlinePageTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private func launch() -> XCUIApplication {
        XCUIApplication.reused(
            mock: "chatview",
            environment: [
                "HERDR_STEADY_CARET": "1",
                "HERDR_MOCK_STILL": "1",
                "HERDR_MOCK_CHAT_INLINE_PAGES": "1",
            ],
            acrossConfigurations: true
        )
    }

    private func openAgent(_ name: String, in app: XCUIApplication) {
        app.showSidebarIfHidden()
        let row = app.staticTexts[name].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list \(name)")
        row.tap()
    }

    /// A page that leaves its margins at the browser's defaults is shown down to its last line:
    /// the card is as tall as the page, which has nothing to scroll then.
    func testPageWithDefaultMarginsIsShownWhole() {
        let app = launch()
        openAgent("herdr-app", in: app)

        // The cards are in the reverse order of the reply's links.
        let showButtons = app.buttons.matching(identifier: "chat-file-show-here")
        XCTAssertTrue(
            poll(12, every: 0.3) { showButtons.count >= 3 },
            "the three interactive page cards should offer Show here"
        )
        showButtons.element(boundBy: 2).tap()

        let card = app.otherElements["interactive-page-inline-card"].firstMatch
        let firstLine = app.webViews.firstMatch.staticTexts["Opening hours"]
        let lastLine = app.webViews.firstMatch.staticTexts["Last line of the page"]
        XCTAssertTrue(lastLine.exists(within: 45), "the page should render inside the reply")
        let whole = poll(8, every: 0.3) {
            card.frame.minY <= firstLine.frame.minY && lastLine.frame.maxY <= card.frame.maxY
        }
        attach(app, "inline-page-default-margins")
        XCTAssertTrue(whole, "the page is cut off: last line \(lastLine.frame), card \(card.frame)")
        XCTAssertLessThan(
            card.frame.maxY - lastLine.frame.maxY, 60,
            "no empty room below the page: last line \(lastLine.frame), card \(card.frame)"
        )
    }

    /// Page does not run before tap, runs inline after tapping "Show here" (its own button reacts),
    /// "Hide" stops and removes it, and starting a second page hides the first.
    func testShowHereRunsPageInlineHideRemovesItAndSecondHidesFirst() {
        let app = launch()
        openAgent("herdr-app", in: app)

        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))

        // Wait for the "Show here" buttons of the two page cards used here.
        let showButtons = app.buttons.matching(identifier: "chat-file-show-here")
        XCTAssertTrue(
            poll(12, every: 0.3) { showButtons.count >= 2 },
            "both interactive page cards should offer Show here"
        )

        // Nothing runs before the user asks.
        XCTAssertEqual(app.webViews.count, 0, "no inline page web view should run before tapping Show here")
        XCTAssertFalse(
            app.otherElements["interactive-page-inline-card"].exists,
            "inline page container must not exist before tapping Show here"
        )
        attach(app, "inline-page-before-tap")

        // Tap the first card's "Show here" button.
        let firstButton = showButtons.element(boundBy: 0)
        XCTAssertEqual(firstButton.label, "Show here")
        firstButton.tap()

        // Action now reads "Hide" and the page runs inline under its card.
        XCTAssertTrue(
            poll(8, every: 0.2) { firstButton.label == "Hide" },
            "tapped card's action should switch to Hide"
        )
        let webView = app.webViews.firstMatch
        XCTAssertTrue(
            webView.staticTexts["Not added yet"].exists(within: 45),
            "first inline page should render inside the reply"
        )
        webView.buttons["Add gift box"].tap()
        XCTAssertTrue(
            webView.staticTexts["Added 1"].exists(within: 8),
            "inline page's own interactive button should react"
        )
        attach(app, "inline-page-first-running")

        // Starting the second page hides the first so at most one page runs inline per chat.
        let secondButton = showButtons.element(boundBy: 1)
        XCTAssertEqual(secondButton.label, "Show here")
        secondButton.tap()

        XCTAssertTrue(
            poll(8, every: 0.2) { firstButton.label == "Show here" && secondButton.label == "Hide" },
            "starting the second page should switch the first back to Show here"
        )
        // Counted by the page's own container: XCUITest lists one WKWebView as two nested web views.
        XCTAssertEqual(
            app.otherElements.matching(identifier: "interactive-page-inline-card").count,
            1,
            "at most one inline page should run per chat"
        )
        XCTAssertTrue(
            webView.staticTexts["0 tasks checked"].exists(within: 30),
            "second inline page should render inside the reply"
        )
        webView.buttons["Check task"].tap()
        XCTAssertTrue(
            webView.staticTexts["1 tasks checked"].exists(within: 8),
            "second inline page's button should react"
        )
        attach(app, "inline-page-second-running")

        // Tapping "Hide" stops and removes the inline page.
        secondButton.tap()
        XCTAssertTrue(
            poll(8, every: 0.2) { secondButton.label == "Show here" },
            "tapping Hide should switch the action back to Show here"
        )
        XCTAssertTrue(
            webView.gone(within: 8),
            "tapping Hide should remove the inline web view"
        )
        XCTAssertFalse(
            app.otherElements["interactive-page-inline-card"].exists,
            "tapping Hide should remove the inline page container"
        )
        attach(app, "inline-page-after-hide")
    }
}
