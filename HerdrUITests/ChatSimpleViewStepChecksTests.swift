import XCTest

/// Step 1 (#1549) verification checks for plain-word work summaries and Simple View on
/// both iPhone and iPad:
/// - Simple View / Show details at the largest text size (24 pt + Accessibility XXXL)
/// - Show details choice survives an app restart
/// - Long 24-step work collapses to one line so the answer stays in sight without scrolling
/// - An approval card stays visible in both Simple View and Detailed View
final class ChatSimpleViewStepChecksTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func openHerdrApp(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let row = app.staticTexts["herdr-app"].firstMatch
        if !row.exists {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            if idle.exists(within: 4) { idle.tapToExpand() }
        }
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app", file: file, line: line)
        row.tap()
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "chat-view must open", file: file, line: line)
    }

    private func launchChat(
        environment: [String: String],
        arguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchArguments += arguments
        app.launchEnvironment.merge([
            "HERDR_STEADY_CARET": "1",
            "HERDR_MOCK_STILL": "1",
            "HERDR_SCREENSHOT_MOCK": "chatview",
        ]) { _, new in new }
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad,
           app.windows.firstMatch.exists(within: 10),
           !app.isFullScreen
        {
            app.restoreFullScreen()
        }
        return app
    }

    /// Simple View / Show details works at the largest text size on iPhone and iPad, fits
    /// within the chat column without overflow, and the choice survives an app restart.
    func testSimpleViewAndShowDetailsAtLargestTextSizeAndSurvivesRestart() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let largeArgs = [
            "-chat.fontSize", "24",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]

        // 1. Fresh launch defaults to Simple View at largest text size.
        let app = launchChat(
            environment: ["HERDR_MOCK_CHAT_SIMPLE": "1"],
            arguments: largeArgs
        )
        openHerdrApp(in: app)
        let chat = app.otherElements["chat-view"].firstMatch

        let summary = app.buttons["chat-work-simple"].firstMatch
        XCTAssertTrue(summary.exists(within: 8), "simple view should render plain-word work summary at largest text size")
        XCTAssertLessThanOrEqual(
            summary.frame.maxX,
            chat.frame.maxX + 2.0,
            "simple summary must fit within chat column at largest text size"
        )
        attach(app, "step1-1549-simple-largest-\(device)")

        // 2. Toggle Show details ON via the chat menu.
        let menu = app.buttons["terminal-actions"].firstMatch
        XCTAssertTrue(menu.exists(within: 5))
        menu.tap()
        let toggle = app.buttons["chat-toggle-details"].firstMatch
        XCTAssertTrue(toggle.exists(within: 5), "chat menu should offer Show details")
        XCTAssertTrue(app.scrollMenu(to: "chat-toggle-details"), "scrolling the menu must reach Show details")
        toggle.tap()

        let detailSteps = app.buttons["chat-steps"].firstMatch
        XCTAssertTrue(detailSteps.exists(within: 6), "detailed view should show step-count header")
        XCTAssertLessThanOrEqual(
            detailSteps.frame.maxX,
            chat.frame.maxX + 2.0,
            "detailed step header must fit within chat column at largest text size"
        )
        attach(app, "step1-1549-details-largest-\(device)")

        // 3. Restart the app with `HERDR_MOCK_CHAT_SHOW_DETAILS=keep` and assert Show details survived.
        app.terminate()
        let relaunched = launchChat(
            environment: [
                "HERDR_MOCK_CHAT_SIMPLE": "1",
                "HERDR_MOCK_CHAT_SHOW_DETAILS": "keep",
            ],
            arguments: largeArgs
        )
        openHerdrApp(in: relaunched)
        XCTAssertTrue(
            relaunched.buttons["chat-steps"].firstMatch.exists(within: 8),
            "Show details choice must survive an app restart"
        )

        // 4. Toggle back to Simple View (Hide details), restart, and verify Simple View persisted.
        let relaunchedMenu = relaunched.buttons["terminal-actions"].firstMatch
        XCTAssertTrue(relaunchedMenu.exists(within: 5))
        relaunchedMenu.tap()
        let hideDetails = relaunched.buttons["chat-toggle-details"].firstMatch
        XCTAssertTrue(hideDetails.exists(within: 5))
        XCTAssertTrue(relaunched.scrollMenu(to: "chat-toggle-details"), "scrolling the menu must reach Hide details")
        // The chat behind the menu keeps updating. That must not put the menu back at its top,
        // or nobody has the time to read and choose a lower entry.
        hideDetails.waitForSettledFrame()
        let reached = hideDetails.frame
        let moved = poll(4, every: 0.3) {
            !hideDetails.isHittableOnScreen || abs(hideDetails.frame.minY - reached.minY) > 2
        }
        XCTAssertFalse(moved, "the scrolled menu must stay where it is while it is open")
        attach(relaunched, "step1-1549-menu-scrolled-largest-\(device)")
        hideDetails.tap()
        XCTAssertTrue(
            relaunched.buttons["chat-work-simple"].firstMatch.exists(within: 6),
            "Hide details must return to simple view"
        )

        relaunched.terminate()
        let thirdLaunch = launchChat(
            environment: [
                "HERDR_MOCK_CHAT_SIMPLE": "1",
                "HERDR_MOCK_CHAT_SHOW_DETAILS": "keep",
            ],
            arguments: largeArgs
        )
        openHerdrApp(in: thirdLaunch)
        XCTAssertTrue(
            thirdLaunch.buttons["chat-work-simple"].firstMatch.exists(within: 8),
            "Simple view choice must survive an app restart"
        )
    }

    /// A 24-step finished work group collapses to a single plain-word line in Simple View so
    /// the result-first answer and the pending approval card both stay visible on screen.
    func testLongWorkKeepsAnswerAndApprovalVisibleInSimpleView() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = launchChat(environment: ["HERDR_MOCK_CHAT_SIMPLE": "long"])
        openHerdrApp(in: app)
        let chat = app.otherElements["chat-view"].firstMatch

        let summary = app.buttons["chat-work-simple"].firstMatch
        XCTAssertTrue(summary.exists(within: 8), "24-step work should collapse into one summary button")

        let answerHeading = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "Release 1.4 is ready")
        ).firstMatch
        XCTAssertTrue(answerHeading.exists(within: 8), "result-first answer must be present")
        XCTAssertTrue(
            answerHeading.frame.minY >= chat.frame.minY - 2 && answerHeading.frame.maxY <= chat.frame.maxY + 2,
            "long work must not push the answer out of sight in simple view (answer: \(answerHeading.frame), chat: \(chat.frame))"
        )

        let approval = app.descendants(matching: .any)["chat-ask"].firstMatch
        XCTAssertTrue(approval.exists(within: 6), "approval card must stay visible in simple view")
        let approveButton = app.buttons["chat-ask-option-0"].firstMatch
        XCTAssertTrue(approveButton.exists(within: 5), "Approve option must be reachable in simple view")
        attach(app, "step1-1549-long-work-approval-\(device)")

        // Switch to Show details: approval must stay visible there too.
        let menu = app.buttons["terminal-actions"].firstMatch
        XCTAssertTrue(menu.exists(within: 5))
        menu.tap()
        let showDetails = app.buttons["chat-toggle-details"].firstMatch
        XCTAssertTrue(showDetails.exists(within: 5))
        showDetails.tap()

        XCTAssertTrue(
            app.descendants(matching: .any)["chat-ask"].firstMatch.exists(within: 6),
            "approval card must stay visible in Show details too"
        )
    }
}
