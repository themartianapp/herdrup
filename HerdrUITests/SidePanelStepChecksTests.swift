import XCTest

/// Step 2 (#1550) verification checks for the side panel on iPhone and iPad:
/// - iPad start page and report screenshots, plus largest text size
/// - iPad movable edge divider drag changes panel width and survives closing and reopening
/// - iPhone sheet opens at half height and drags to full height and back
/// - iPad hardware keyboard shortcuts (`Cmd+Shift+]`, `Cmd+Shift+[`, `Cmd+T`, `Cmd+W`, `Esc`)
final class SidePanelStepChecksTests: XCTestCase {
    private var rotated = false

    override func setUp() {
        continueAfterFailure = false
        rotated = false
    }

    override func tearDown() {
        if rotated {
            XCUIDevice.shared.orientation = .portrait
        }
    }

    private func launchPanel(
        fixture: String,
        arguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchArguments += arguments
        app.launchEnvironment.merge([
            "HERDR_STEADY_CARET": "1",
            "HERDR_MOCK_STILL": "1",
            "HERDR_SIDE_PANEL_FIXTURE": fixture,
            "HERDR_SCREENSHOT_MOCK": "chatview",
        ]) { _, new in new }
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad,
           app.windows.firstMatch.exists(within: 10),
           !app.isFullScreen
        {
            app.restoreFullScreen()
        }
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        return app
    }

    /// iPad: dragging the side panel's movable edge changes its width, and the chosen width
    /// survives closing and reopening the panel.
    func testIPadSidePanelDragEdgeWidthSurvivesCloseAndReopen() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "docked edge resize is iPad-only")
        XCUIDevice.shared.orientation = .landscapeLeft
        rotated = true

        let app = launchPanel(fixture: "report")
        let panel = app.descendants(matching: .any)["chat-tools-panel"].firstMatch
        let divider = app.descendants(matching: .any)["chat-tools-resize"].firstMatch
        XCTAssertTrue(panel.exists(within: 10), "side panel must be docked on iPad landscape")
        XCTAssertTrue(divider.exists(within: 8), "movable edge divider must exist")
        panel.waitForSettledFrame()

        let initialWidth = panel.frame.width
        attach(app, "step2-1550-ipad-report-before-drag")

        // Drag the divider left by 100 pt to widen the panel.
        let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let target = start.withOffset(CGVector(dx: -100, dy: 0))
        start.press(forDuration: 0.15, thenDragTo: target)
        panel.waitForSettledFrame()

        let widenedWidth = panel.frame.width
        XCTAssertGreaterThan(
            widenedWidth,
            initialWidth + 30,
            "dragging the panel edge left must widen the panel (before: \(initialWidth), after: \(widenedWidth))"
        )
        attach(app, "step2-1550-ipad-report-after-drag")

        // Close the panel and reopen it; width must survive.
        let close = app.buttons["chat-tools-close"].firstMatch
        XCTAssertTrue(close.exists(within: 5))
        close.tap()
        XCTAssertTrue(panel.gone(within: 5), "panel must close")

        let toggle = app.buttons["chat-tools-toggle"].firstMatch
        XCTAssertTrue(toggle.exists(within: 5))
        toggle.tap()
        XCTAssertTrue(panel.exists(within: 6), "panel must reopen")
        panel.waitForSettledFrame()

        XCTAssertEqual(
            panel.frame.width,
            widenedWidth,
            accuracy: 6.0,
            "panel width must survive closing and reopening"
        )
    }

    /// iPhone: the side panel sheet opens at half height (`.medium`), drags up to full height
    /// (`.large`), and drags back down to half height.
    func testIPhoneSidePanelSheetTwoHeights() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "two-height sheet is iPhone-only")
        let app = launchPanel(fixture: "report")
        let panel = app.descendants(matching: .any)["chat-tools-panel"].firstMatch
        XCTAssertTrue(panel.exists(within: 10), "side panel sheet must open on iPhone")
        panel.waitForSettledFrame()

        let halfFrame = panel.frame
        let halfHeight = halfFrame.height
        let screenHeight = app.frame.height
        XCTAssertLessThan(
            halfHeight,
            screenHeight * 0.72,
            "initial report sheet must open at half height (panel: \(halfHeight), screen: \(screenHeight))"
        )
        attach(app, "step2-1550-iphone-sheet-half")

        // Drag the top of the sheet upward to expand to full height.
        let topOfSheet = panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.03))
        let nearTopOfScreen = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08))
        topOfSheet.press(forDuration: 0.1, thenDragTo: nearTopOfScreen)
        panel.waitForSettledFrame()

        let fullHeight = panel.frame.height
        XCTAssertGreaterThan(
            fullHeight,
            halfHeight + 120,
            "dragging the sheet upward must expand to full height (half: \(halfHeight), full: \(fullHeight))"
        )
        attach(app, "step2-1550-iphone-sheet-full")

        // Drag back down and let go at rest just above the half-height position. Released below
        // it, or still moving down, the system closes the sheet instead.
        let fullTop = panel.frame.minY
        let expandedTop = panel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.03))
        let nearHalf = expandedTop.withOffset(CGVector(dx: 0, dy: halfFrame.minY - fullTop - 30))
        expandedTop.press(
            forDuration: 0.1,
            thenDragTo: nearHalf,
            withVelocity: .slow,
            thenHoldForDuration: 0.5
        )
        XCTAssertTrue(panel.exists(within: 3), "dragging down to the middle must not close the sheet")
        panel.waitForSettledFrame()

        XCTAssertEqual(
            panel.frame.height,
            halfHeight,
            accuracy: 24,
            "dragging the sheet down must return to half height (full: \(fullHeight))"
        )
        attach(app, "step2-1550-iphone-sheet-half-again")
    }

    /// Side panel start page and report fit cleanly at the largest text size on iPhone and iPad.
    func testSidePanelStartAndReportAtLargestTextSize() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let largeArgs = [
            "-chat.fontSize", "24",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]

        let startApp = launchPanel(fixture: "start", arguments: largeArgs)
        let startPage = startApp.descendants(matching: .any)["side-panel-start-page"].firstMatch
        XCTAssertTrue(startPage.exists(within: 10), "start page must render at largest text size")
        startPage.waitForSettledFrame()
        // With no tabs open the heading is in the panel's top bar, beside the close button.
        let heading = startApp.staticTexts["chat-tools-title"].firstMatch
        let close = startApp.buttons["chat-tools-close"].firstMatch
        XCTAssertTrue(heading.exists(within: 5))
        XCTAssertTrue(close.exists(within: 5))
        XCTAssertGreaterThanOrEqual(heading.frame.minX, startPage.frame.minX - 2.0)
        XCTAssertLessThanOrEqual(heading.frame.maxX, close.frame.minX + 2.0, "heading must not run into Close")
        XCTAssertLessThanOrEqual(close.frame.maxX, startPage.frame.maxX + 2.0)
        attach(startApp, "step2-1550-start-largest-\(device)")

        startApp.terminate()

        let reportApp = launchPanel(fixture: "report", arguments: largeArgs)
        let pdf = reportApp.descendants(matching: .any)["chat-file-pdf-view"].firstMatch
        XCTAssertTrue(pdf.exists(within: 10), "report PDF must render at largest text size")
        pdf.waitForSettledFrame()
        attach(reportApp, "step2-1550-report-largest-\(device)")
    }

    /// iPad hardware keyboard shortcuts control the side panel: switch tabs (`Cmd+Shift+]`,
    /// `Cmd+Shift+[`), open start page (`Cmd+T`), close tab (`Cmd+W`), and exit full size (`Esc`).
    func testIPadSidePanelKeyboardShortcuts() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "hardware keyboard shortcuts check is iPad-only")
        XCUIDevice.shared.orientation = .landscapeLeft
        rotated = true

        let app = launchPanel(fixture: "report")
        let pdf = app.descendants(matching: .any)["chat-file-pdf-view"].firstMatch
        XCTAssertTrue(pdf.exists(within: 10), "report fixture starts on Shop report PDF tab")

        // The simulator loses the key it attaches its keyboard for: one that does nothing first.
        app.typeKey(.F19, modifierFlags: .control)
        Thread.sleep(forTimeInterval: 0.5)

        // Cmd+Shift+] switches to the next tab (Website interactive page).
        app.typeKey("]", modifierFlags: [.command, .shift])
        let page = app.descendants(matching: .any)["interactive-page-webview"].firstMatch
        XCTAssertTrue(page.exists(within: 6), "Cmd+Shift+] must switch to the next tab")

        // Cmd+Shift+[ switches back to the previous tab (Shop report PDF).
        app.typeKey("[", modifierFlags: [.command, .shift])
        XCTAssertTrue(pdf.exists(within: 6), "Cmd+Shift+[ must switch back to the previous tab")

        // Cmd+T opens the "Made in this chat" start page.
        app.typeKey("t", modifierFlags: .command)
        let startPage = app.descendants(matching: .any)["side-panel-start-page"].firstMatch
        XCTAssertTrue(startPage.exists(within: 6), "Cmd+T must open the start page")
        attach(app, "step2-1550-ipad-shortcuts-start")

        // Select the Shop report tab again, then Cmd+W closes it (leaving Website active).
        let reportTab = app.buttons["side-panel-tab-file:fixture-shop-report"].firstMatch
        XCTAssertTrue(reportTab.exists(within: 5))
        reportTab.tap()
        XCTAssertTrue(pdf.exists(within: 6))

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(reportTab.gone(within: 6), "Cmd+W must close the active tab")
        XCTAssertTrue(page.exists(within: 6), "closing first tab should select remaining Website tab")

        // Enter full size, then press Escape to exit full size.
        let fullSize = app.buttons["side-panel-fullsize"].firstMatch
        XCTAssertTrue(fullSize.exists(within: 5))
        fullSize.tap()
        let divider = app.descendants(matching: .any)["chat-tools-resize"].firstMatch
        XCTAssertTrue(divider.gone(within: 5), "full size hides the docked divider")

        app.pressHardwareKey(.escape)
        XCTAssertTrue(divider.exists(within: 6), "Escape must exit full size back to docked panel")

        // The same after a tap in the page, which can take the keyboard focus.
        fullSize.tap()
        XCTAssertTrue(divider.gone(within: 5), "full size hides the docked divider")
        let webView = app.webViews.firstMatch
        XCTAssertTrue(webView.buttons["Add gift box"].exists(within: 10))
        webView.buttons["Add gift box"].tap()
        XCTAssertTrue(webView.staticTexts["Added 1"].exists(within: 8), "the page must answer the tap")

        app.pressHardwareKey(.escape)
        XCTAssertTrue(divider.exists(within: 6), "Escape must exit full size after a tap in the page")
    }
}
