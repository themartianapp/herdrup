import XCTest
import UIKit

/// On iPad two of these tests shrink the app into a window and one moves it, which iPadOS keeps
/// for later launches. Each returns the app to full screen when it ends (`restoreFullScreenAfterTest`,
/// HerdrUITests/Support/FullScreen.swift), so the class can run anywhere in the `ipad` shard.
final class AgentListChromeTests: XCTestCase {
    /// A drag that catches the window's title bar moves the window, and iPadOS keeps it there for
    /// every later launch: restoreFullScreen must undo that too, or one slip fails other tests.
    func testAMovedIPadWindowReturnsToFullScreen() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "iPad windows")
        let app = XCUIApplication.launched(mock: "list")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.exists(within: 10))
        window.titleBar.press(forDuration: 0.6, thenDragTo: window.titleBar.withOffset(CGVector(dx: 300, dy: 120)))
        window.waitForSettledFrame()
        XCTAssertFalse(app.isFullScreen, "the drag should have moved the window: \(window.frame)")
        app.restoreFullScreen()
    }

    func testBackReturnsFromAgentsToMachines() {
        let app = XCUIApplication.launched(mock: "list")
        let back = app.buttons[UIDevice.current.userInterfaceIdiom == .pad ? "agents-back" : "Back"].firstMatch
        XCTAssertTrue(back.exists(within: 10))
        if UIDevice.current.userInterfaceIdiom == .pad {
            restoreFullScreenAfterTest(app)
            let window = app.windows.firstMatch
            // iPadOS can restore a compact window from an earlier launch. Resize only
            // a full-screen window: a minimum-size window cannot shrink any further.
            if window.frame.minX == 0 && window.frame.minY == 0 {
                window.coordinate(withNormalizedOffset: CGVector(dx: 0.997, dy: 0.997))
                    .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.82)))
            }
            XCTAssertTrue(window.frame.minX > 0 || window.frame.minY > 0,
                          "Back must be exercised in a system window, not just full screen")
        }
        XCTAssertTrue(back.isHittableOnScreen)
        back.tap()
        XCTAssertTrue(app.staticTexts["See and steer the coding agents on your computer"].exists(within: 5))
    }

    /// iPad: Back leads in full screen (no window controls on the left), joins the
    /// right-hand capsule in a window, and in a window the bar sits inside the window's
    /// top edge instead of touching it. It leaves full screen and returns to it at the end.
    func testAIPadBackFollowsFullScreenAndWindowMode() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("iPad window modes only")
        }
        continueAfterFailure = false
        let app = XCUIApplication.launched(mock: "list")
        restoreFullScreenAfterTest(app)
        let window = app.windows.firstMatch
        let back = app.buttons["agents-back"].firstMatch
        let title = app.staticTexts["Agents"].firstMatch
        let newAgent = app.buttons["New agent"].firstMatch
        XCTAssertTrue(back.exists(within: 10))

        let startedFullScreen = window.frame.minX == 0 && window.frame.minY == 0
        if startedFullScreen {
            attach(app, "ipad-fullscreen-back-left")
            XCTAssertLessThan(back.frame.maxX, title.frame.minX, "full screen: Back is left of the title")
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.997, dy: 0.997))
                .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.82)))
        }
        XCTAssertTrue(window.frame.minX > 0 || window.frame.minY > 0, "must be in a window")
        XCTAssertTrue(back.exists(within: 5))
        window.waitForSettledFrame()
        attach(app, "ipad-window-back-right")
        XCTAssertGreaterThan(back.frame.minX, title.frame.maxX, "window: Back joins the right-hand capsule")
        // The window controls' pill is ~21.5 pt tall, centred ~31.5 pt below the window's
        // top; the sidebar panel starts 10 pt down. The capsules match the pill instead of
        // a 44 pt capsule flush against the panel's top edge.
        assertLinesUpWithWindowControls(newAgent, in: window, "Agents")
        XCTAssertTrue(back.isHittableOnScreen)
        // Gram's header is built from the same bar: it must sit inside the edge too.
        let refresh = app.buttons["Refresh"].firstMatch
        for _ in 0..<3 where !refresh.exists {
            app.buttons["Gram"].firstMatch.tap()
            _ = refresh.exists(within: 3)
        }
        XCTAssertTrue(refresh.exists, "Gram should open with its header")
        refresh.waitForSettledFrame()   // the section switch may still be animating
        attach(app, "ipad-window-gram")
        assertLinesUpWithWindowControls(refresh, in: window, "Gram")
        if !startedFullScreen {
            // The window survived from an earlier run; the window case above still ran.
            throw XCTSkip("started in a restored window: the full-screen half was not exercised")
        }
    }

    /// On iPad the voice card floats below the status bar, so the clock stays while it is open.
    func testVoiceCardLeavesTheClockOnIPad() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("the card covers the status bar's row on iPhone")
        }
        continueAfterFailure = false
        /// The screen once `element` is there, with the clock at its top left.
        func screen(_ element: (XCUIApplication) -> XCUIElement,
                    _ environment: [String: String] = [:]) throws -> ScreenPixels {
            let app = XCUIApplication.launched(mock: "list", environment: environment)
            XCTAssertTrue(element(app).exists(within: 15), app.debugDescription)
            element(app).waitForSettledFrame()
            let shot = XCUIScreen.main.screenshot()
            attach(shot, environment.isEmpty ? "ipad-list" : "ipad-voice-card")
            return try XCTUnwrap(ScreenPixels(shot))
        }
        func list() throws -> ScreenPixels { try screen { $0.buttons["New agent"].firstMatch } }
        let clock = CGRect(x: 8, y: 3, width: 72, height: 22)

        let before = try list()
        let card = try screen({ $0.buttons["voice-command-cancel"].firstMatch },
                              ["HERDR_MOCK_VOICE_TRANSCRIPT": "message the herdr agent hello",
                               "HERDR_MOCK_VOICE_HOLD": "1"])
        // A minute can pass between the two launches: the list after it then has the card's time.
        XCTAssertTrue(try before.shareDrawn(in: clock, alsoIn: card) > 0.8
                        || list().shareDrawn(in: clock, alsoIn: card) > 0.8,
                      "the clock must stay readable while the voice card is open")
    }

    /// Pixels, not element frames: a control's frame includes its 44 pt tap band, so it is
    /// the same either way. Just inside the capsule's left edge (no glyph there), the
    /// capsule colour must show at the controls' centre line and NOT 4 pt below the
    /// panel's top edge, where the old 44 pt capsule began.
    private func assertLinesUpWithWindowControls(_ control: XCUIElement, in window: XCUIElement,
                                                 _ section: String) {
        let shot = XCUIScreen.main.screenshot()
        guard let image = shot.image.cgImage,
              let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else {
            return XCTFail("\(section): no screenshot to measure")
        }
        // The sampler reads 8-bit RGB(A)/BGR(A) with any alpha byte last.
        let alphaFirst = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst]
            .contains(CGImageAlphaInfo(rawValue: image.alphaInfo.rawValue) ?? .none)
        guard image.bitsPerComponent == 8, image.bitsPerPixel >= 24, !alphaFirst else {
            return XCTFail("\(section): unexpected screenshot format \(image.bitsPerComponent)/\(image.bitsPerPixel) \(image.alphaInfo.rawValue)")
        }
        let scale = CGFloat(image.width) / shot.image.size.width
        func luminance(_ x: CGFloat, _ y: CGFloat) -> Int {
            let px = Int(x * scale), py = Int(y * scale)
            let i = py * image.bytesPerRow + px * (image.bitsPerPixel / 8)
            return (Int(bytes[i]) + Int(bytes[i + 1]) + Int(bytes[i + 2])) / 3
        }
        let x = control.frame.minX + 3
        let capsule = luminance(x, window.frame.minY + 31.5)
        let panel = luminance(control.frame.midX, window.frame.minY + 60)  // below the bar
        let nearEdge = luminance(x, window.frame.minY + 14)
        XCTAssertGreaterThan(abs(capsule - panel), 6, "\(section): the capsule should show on the controls' line")
        XCTAssertLessThan(abs(nearEdge - panel), 4,
                          "\(section): the capsule must not reach up to the panel's top edge")
    }

    /// Review 18eed7969b1da445 F1: compact width has no floating sidebar, yet ⌘K flips the stored
    /// choice; that must not take the keyboard from the Agents search on screen.
    func testCommandKInCompactWidthKeepsAgentSearchFocused() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else { throw XCTSkip("Compact width only") }
        let app = XCUIApplication.launched(mock: "list")
        let toggle = app.buttons["agent-search-toggle"].firstMatch
        XCTAssertTrue(toggle.exists(within: 10), "floating top bar should offer search toggle")
        toggle.tap()
        let search = app.textFields["agent-search"]
        XCTAssertTrue(search.exists(within: 5), "tapping search toggle should reveal agent-search")
        search.tap()
        search.typeText("jar")
        app.typeKey("k", modifierFlags: .command)
        search.typeText("vis")
        XCTAssertEqual(search.value as? String, "jarvis", "⌘K must leave the search focused")
        XCTAssertTrue(app.staticTexts["jarvis"].exists)
        XCTAssertFalse(app.staticTexts["vetrina"].exists, "the filter still applies")
    }

    func testSearchFiltersAndClears() {
        let app = XCUIApplication.launched(mock: "list")
        let toggle = app.buttons["agent-search-toggle"].firstMatch
        XCTAssertTrue(toggle.exists(within: 10), "floating top bar should offer search toggle")
        XCTAssertTrue(toggle.isHittableOnScreen)

        let search = app.textFields["agent-search"]
        XCTAssertFalse(search.exists, "agent search starts collapsed")

        toggle.tap()
        XCTAssertTrue(search.exists(within: 5), "tapping search toggle should reveal agent-search")
        XCTAssertFalse(app.buttons["Clear search"].exists, "nothing to clear yet")

        search.tap()
        search.typeText("jarvis")
        XCTAssertTrue(app.staticTexts["jarvis"].exists)
        XCTAssertFalse(app.staticTexts["vetrina"].exists)

        app.buttons["Clear search"].tap()
        XCTAssertTrue(app.staticTexts["vetrina"].exists(within: 5))
        XCTAssertFalse(app.buttons["Clear search"].exists)
        XCTAssertTrue(search.exists, "clearing search text keeps the field open")

        // Closing via the toggle clears an active filter and collapses the field.
        search.tap()
        search.typeText("jarvis")
        XCTAssertFalse(app.staticTexts["vetrina"].exists)
        toggle.tap()
        XCTAssertTrue(search.gone(within: 5), "tapping search toggle again should collapse the field")
        XCTAssertTrue(app.staticTexts["vetrina"].exists(within: 5),
                      "closing search should clear the filter and restore the roster")
    }

    /// Every section's sidebar hides and comes back, and the Hide button works again once it
    /// does.
    ///
    /// IT TAPS THE TOGGLE AND CHECKS WHAT HAPPENS INSTEAD OF ASKING `isHittable`. Right after a
    /// restore in Gram or Settings, XCTest called the on-screen Hide button not hittable for
    /// 1-4 s, or raised "Failed to determine hittability", while the app was idle and its own
    /// hit tests answered with that button: no main-thread stall over 150 ms in that window
    /// (j_379d859d), UIKit and accessibility hit tests in the app returned Hide (j_0550e5f9).
    /// That lag is in XCTest's/the simulator's accessibility routing, not the app, and a tap
    /// sent during it is acted on late (j_b8c54c8d), so each tap gets 8 s to show its outcome.
    /// A Hide button that stops working still fails: the panel never hides.
    func testTabletSidebarCanHideAndRestoreInEverySection() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Tablet split view") }
        let app = XCUIApplication.launched(mock: "list")
        // "Hide sidebar" (in the panel) and the floating "Show sidebar" share this identifier,
        // and a hidden panel stays in the tree offscreen with its Hide button: the toggle that
        // counts is the one on screen. The panel is hidden when Show is on screen and Hide is not.
        // Each toggle's frame is read once (`frameOnScreen`) and that read is what gets tapped.
        func onScreenFrame(_ label: String) -> CGRect? {
            // Not `.lazy.compactMap(…).first`: that reads the frame a second time and unwraps
            // it, so a toggle sliding off between the two reads crashed the test runner.
            let toggles = app.buttons.matching(
                NSPredicate(format: "identifier == 'terminal-sidebar-toggle' AND label == %@", label))
            for toggle in toggles.allElementsBoundByIndex {
                if let frame = toggle.frameOnScreen { return frame }
            }
            return nil
        }
        func flip(_ from: String, to: String, in section: String) {
            var target: CGRect?
            XCTAssertTrue(poll(10, every: 0.2) { target = onScreenFrame(from); return target != nil },
                          "\(section): \(from) on screen")
            guard let target else { return }
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: target.midX, dy: target.midY)).tap()
            XCTAssertTrue(poll(8, every: 0.2) { onScreenFrame(to) != nil && onScreenFrame(from) == nil },
                          "\(section): tapping \(from) should leave only \(to) on screen")
        }
        for section in ["Agents", "Gram", "Settings"] {
            if section != "Agents" { app.buttons[section].firstMatch.tap() }
            flip("Hide sidebar", to: "Show sidebar", in: section)
            flip("Show sidebar", to: "Hide sidebar", in: section)
            // The restored Hide button works: it hides the panel again.
            flip("Hide sidebar", to: "Show sidebar", in: section)
            flip("Show sidebar", to: "Hide sidebar", in: section)
        }
    }

    /// Toolbar cleanup (iPhone + iPad):
    /// A. Agents list top bar removes the terminal icon and keeps search, +, and the all-agents clock.
    /// B. Agent view top bar (Chat and Terminal) shows the all-agents clock with the same live
    ///    unread badge and opens the all-agents prompt history ("Waiting on agents"), with at
    ///    most one popover open when both clocks are visible side by side on iPad.
    func testToolbarRemovesListTerminalAndShowsAllAgentsClockInAgentView() {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let device = isPad ? "ipad" : "iphone"
        let app = XCUIApplication.launched(mock: "chatview", environment: ["HERDR_MOCK_PROMPT_LOG": "1"])

        let listClock = app.buttons["prompt-log-button"].firstMatch
        XCTAssertTrue(listClock.exists(within: 12), "Agents list bar must keep the all-agents clock")
        XCTAssertTrue(app.buttons["agent-search-toggle"].firstMatch.exists(within: 4),
                      "Agents list bar must keep Search")
        XCTAssertTrue(app.buttons["New agent"].firstMatch.exists(within: 4),
                      "Agents list bar must keep + (New agent)")
        XCTAssertFalse(app.buttons["New terminal"].firstMatch.exists,
                       "Agents list bar must not show the removed New terminal button")

        let listBadge = listClock.value as? String ?? ""
        XCTAssertEqual(listBadge, "1", "all-agents clock on the list should show live unread badge")
        attach(app, "toolbar-agents-list-\(device)")

        // Open an omp agent (opens in Chat mode) and verify the header clock is the all-agents
        // clock with the same badge and opens "Waiting on agents" (not the per-agent sheet).
        let agentRow = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(agentRow.exists(within: 8))
        agentRow.tap()

        let paneClock = app.buttons["pane-prompt-log-button"].firstMatch
        XCTAssertTrue(paneClock.exists(within: 10), "Agent Chat view must show the all-agents clock")
        XCTAssertEqual(paneClock.value as? String ?? "", listBadge,
                       "Agent view clock must show the same live unread count as the list clock")
        attach(app, "toolbar-agent-chat-\(device)")

        paneClock.tap()
        let allAgentsHeader = app.staticTexts["Waiting on agents"].firstMatch
        XCTAssertTrue(allAgentsHeader.exists(within: 6),
                      "Agent view clock must open the all-agents prompt history")
        XCTAssertFalse(app.descendants(matching: .any)["agent-prompt-history-sheet"].exists,
                       "Agent view clock must not open the removed per-agent sheet")

        if isPad && listClock.isHittableOnScreen {
            // Wide layout: both clocks visible at once; tapping the list clock keeps only one
            // popover open.
            listClock.tap()
            XCTAssertEqual(app.staticTexts.matching(identifier: "Waiting on agents").count, 1,
                           "only one all-agents popover may be open at a time")
        }

        // Dismiss the popover/sheet.
        let done = app.buttons["Done"].firstMatch
        if done.isHittableOnScreen {
            done.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        }
        XCTAssertTrue(allAgentsHeader.gone(within: 6))

        // Switch to Terminal mode and verify the same all-agents clock + badge stay in place.
        let terminalTab = app.buttons["Terminal"].firstMatch
        if terminalTab.isHittableOnScreen {
            terminalTab.tap()
            XCTAssertTrue(paneClock.exists(within: 6), "Agent Terminal view must keep the all-agents clock")
            XCTAssertEqual(paneClock.value as? String ?? "", listBadge,
                           "Terminal view clock must keep the same live unread badge")
            attach(app, "toolbar-agent-terminal-\(device)")
        }
    }
}
