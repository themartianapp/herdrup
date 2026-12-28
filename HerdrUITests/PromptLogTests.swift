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

    /// herdrup#1012: a prompt whose pane herdr no longer lists (trend-scout's w2:p1 is out of the
    /// mock's live-pane census) reads Unavailable and offers no Open, the same answer the open
    /// handler gives, instead of offering Open for a stopped pane.
    func testAPromptOnAStoppedPaneSaysUnavailable() {
        let app = XCUIApplication.launched(mock: "promptlog")

        let clockButton = app.buttons["prompt-log-button"]
        XCTAssertTrue(clockButton.exists(within: 12), "clock button should appear when prompt_log capability is advertised")
        clockButton.tap()

        let earlier = app.buttons["prompt-log-earlier"]
        XCTAssertTrue(earlier.exists(within: 6), "Earlier disclosure row should exist")
        earlier.tap()
        // `firstMatch`: while the list redraws, the row can be in the tree twice for a moment.
        let row = app.descendants(matching: .any)["prompt-log-row-pl-stopped-1"].firstMatch
        // The last Earlier row: on a phone's half-height sheet the lazy list may not draw it yet.
        let scroll = app.scrollViews["prompt-log-scroll"]
        for _ in 0..<5 where !row.exists(within: 1) {
            scroll.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.exists(within: 4), "the stopped pane's prompt should be listed under Earlier")
        XCTAssertTrue(row.label.contains("trend-scout · Unavailable"),
                      "a prompt on a pane missing from the live census says Unavailable; label: \(row.label)")
        XCTAssertFalse(app.buttons["prompt-log-row-pl-stopped-1"].exists,
                       "a row that opens nothing is not a button")
    }

    /// herdrup#1544: a failed read says so and names the machine, instead of "No recent prompts".
    func testAFailedReadIsNotShownAsNoPrompts() {
        let app = XCUIApplication.launched(mock: "promptlog", environment: ["HERDR_MOCK_PROMPT_LOG_FAIL": "1"])
        let clockButton = app.buttons["prompt-log-button"]
        XCTAssertTrue(clockButton.exists(within: 12), "clock button should appear when prompt_log capability is advertised")
        clockButton.tap()

        let note = app.staticTexts
            .matching(NSPredicate(format: "label MATCHES %@", "Couldn't load prompts: .+")).firstMatch
        XCTAssertTrue(note.exists(within: 6), "the sheet should say which machine's prompts did not load")
        XCTAssertFalse(app.staticTexts["No recent prompts"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "prompt-log-read-failed"
        shot.lifetime = .keepAlways
        add(shot)
    }

    // MARK: Proof of #1595 and #1596 (never merge)

    func testProofAFailedReprobeClearsWithTheNextPoll() {
        assertFailureClears(mode: "reprobe", note: "Couldn't load prompts: pi")
    }

    func testProofAFailedMachineListIsShownAndReadAgain() {
        assertFailureClears(mode: "machines", note: "Couldn't load prompts")
    }

    func testProofAHerdrWithoutMachineStatusCanHaveNoPrompts() {
        let app = openEmptyHistory(mode: "old")
        XCTAssertTrue(app.staticTexts["No recent prompts"].exists(within: 6))
    }

    private func openEmptyHistory(mode: String) -> XCUIApplication {
        let app = XCUIApplication.launched(mock: "promptlog", environment: ["HERDR_MOCK_PROMPT_LOG_PROOF": mode])
        let clockButton = app.buttons["prompt-log-button"]
        XCTAssertTrue(clockButton.exists(within: 12), "clock button should appear when prompt_log capability is advertised")
        // The reads at launch are over, so the next one is the sheet's.
        if mode == "reprobe" { Thread.sleep(forTimeInterval: 5) }
        clockButton.tap()
        return app
    }

    private func assertFailureClears(mode: String, note: String) {
        let app = openEmptyHistory(mode: mode)
        XCTAssertTrue(app.staticTexts[note].exists(within: 6), "the sheet should say \(note)")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "prompt-reads-\(mode)"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(app.staticTexts["No recent prompts"].exists(within: 45),
                      "the next 30 s poll should ask again and clear the note")
    }
}
