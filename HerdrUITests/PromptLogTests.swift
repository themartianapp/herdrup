import XCTest

/// Prompt history (D3 "Sections"): opens the sheet from the Agents top bar clock button,
/// checks the Needs you / Working / New replies sections, expands the Earlier disclosure row,
/// and verifies Mark all read moves unread replies into Earlier.
final class PromptLogTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    func testPromptLogSheetShowsSectionsAndExpandsEarlier() {
        let app = XCUIApplication.launched(mock: "promptlog")

        let clockButton = app.buttons["prompt-log-button"]
        XCTAssertTrue(clockButton.exists(within: 12), "clock button should appear when prompt_log capability is advertised")
        clockButton.tap()

        XCTAssertTrue(app.staticTexts["Waiting on agents"].exists(within: 6),
                      "prompt history sheet should show Waiting on agents header")
        XCTAssertTrue(app.otherElements["prompt-log-section-needs-you"].exists || app.staticTexts["Needs you, 1"].exists,
                      "Needs you section should appear")
        XCTAssertTrue(app.otherElements["prompt-log-section-working"].exists || app.staticTexts["Working, 2"].exists,
                      "Working section should appear")
        XCTAssertTrue(app.otherElements["prompt-log-section-new-replies"].exists || app.staticTexts["New replies, 1"].exists,
                      "New replies section should appear")

        // Queued row is shown inside Working.
        XCTAssertTrue(app.buttons["prompt-log-row-pl-queue-1"].exists(within: 4),
                      "queued prompt row should be visible")

        // Folded Earlier disclosure row expands read replies, including untitled terminal prompt.
        let earlier = app.buttons["prompt-log-earlier"]
        XCTAssertTrue(earlier.exists(within: 4), "Earlier disclosure row should exist")
        XCTAssertFalse(app.buttons["prompt-log-row-pl-earlier-1"].exists,
                       "earlier rows should start folded")
        earlier.tap()
        XCTAssertTrue(app.buttons["prompt-log-row-pl-earlier-1"].exists(within: 4),
                      "tapping Earlier should expand read replies")
        // Style check evidence: the rows as drawn (an archived or gone terminal's row has no Open
        // and says so in its subtitle, herdrup#960).
        let rows = XCTAttachment(screenshot: app.screenshot())
        rows.name = "prompt-log-rows"
        rows.lifetime = .keepAlways
        add(rows)

        // Mark all read clears New replies and folds the unread reply into Earlier. The header
        // button is visible here but XCUITest does not report it as a `.button`, so match it by
        // identifier across element types.
        let markAllRead = app.descendants(matching: .any)["prompt-log-mark-all-read"].firstMatch
        XCTAssertTrue(markAllRead.exists(within: 4),
                      "Mark all read should show while unread replies exist; tree: \(app.debugDescription)")
        markAllRead.tap()
        XCTAssertTrue(markAllRead.gone(within: 4), "Mark all read should disappear once all replies are read")
    }
}
