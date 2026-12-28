import XCTest

/// End-to-end UI test against a mock ordinary `herdrdev/herdr` v0.9.5 host:
/// - No full-screen fork notice appears.
/// - Fork-only surfaces (Gram tab, Settings › Your herd, update card) stay hidden.
/// - An agent without chat opens directly in the terminal via `pane.read` polling without error.
/// - Settings › Machines shows one quiet link offering the HerdrUp version.
/// - Ends with screenshots of the agent list and terminal (plus Settings › Machines).
final class OrdinaryHerdrUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func settingsTab(_ app: XCUIApplication) -> XCUIElement {
        isPad ? app.buttons.matching(NSPredicate(format: "label == 'Settings'")).firstMatch
              : app.tabBars.buttons["Settings"]
    }

    private func gramTab(_ app: XCUIApplication) -> XCUIElement {
        isPad ? app.buttons.matching(NSPredicate(format: "label == 'Gram'")).firstMatch
              : app.tabBars.buttons["Gram"]
    }

    private func record(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "ordinary-herdr-\(name)-\(isPad ? "ipad" : "iphone")"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testOrdinaryHostListsAgentsOpensTerminalAndHidesForkSurfaces() {
        let app = XCUIApplication.launched(mock: "ordinaryherdr")

        // 1. Agent list loads directly — no full-screen fork notice.
        XCTAssertTrue(app.buttons["agent-row-w1:p2"].firstMatch.exists(within: 15),
                      "the working agent should show")
        // The resting agent is in the "Idle" group, which starts folded.
        let firstAgent = app.buttons["agent-row-w1:p1"].firstMatch
        if !firstAgent.exists {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            XCTAssertTrue(idle.exists(within: 5), "the list should offer the Idle group")
            idle.tapToExpand()
        }
        XCTAssertTrue(firstAgent.exists(within: 15), "ordinary herdr agent list should load")
        XCTAssertFalse(app.staticTexts["This daemon is missing the Herdr features"].exists,
                       "full-screen fork notice must not appear for ordinary herdr")
        XCTAssertTrue(app.buttons["agent-row-w1:p2"].exists, "second agent row should appear")

        // Gram tab is hidden once probeFork resolves ordinary herdr.
        XCTAssertTrue(poll(10, every: 0.25) { !self.gramTab(app).exists },
                      "Gram tab should stay hidden on ordinary herdr")

        record(app, "agent-list")

        // 2. Opening an agent without chat lands straight in the terminal without an error.
        firstAgent.tap()
        let actionsButton = app.buttons["terminal-actions"].firstMatch
        XCTAssertTrue(actionsButton.exists(within: 15), "agent should open in terminal")
        XCTAssertFalse(app.buttons["chat-switch-chat"].exists,
                       "Chat switch must not appear when agent has no chat")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'unknown variant'")).firstMatch.exists,
                       "pane.stream fallback must not surface an unknown-variant error")

        // Wait briefly for the first pane.read poll to paint before capturing.
        Thread.sleep(forTimeInterval: 0.6)
        record(app, "terminal")

        // 3. Settings hides fork-only groups and offers one quiet link in Machines.
        if !isPad {
            let back = app.buttons.matching(NSPredicate(format: "label == 'Agents' OR label == 'Back'")).firstMatch
            if back.exists(within: 5) { back.tap() }
        }
        let tab = settingsTab(app)
        XCTAssertTrue(tab.exists(within: 10), "Settings tab should exist")
        tab.tap()

        XCTAssertFalse(app.staticTexts["YOUR HERD"].exists,
                       "fork-only YOUR HERD group should stay hidden on ordinary herdr")
        XCTAssertFalse(app.descendants(matching: .any)["settings-omp-opens-in"].firstMatch.exists,
                       "Chat preference should stay hidden on ordinary herdr")

        if !isPad {
            let machines = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Machines'")).firstMatch
            XCTAssertTrue(machines.exists(within: 10), "Machines row should exist")
            machines.tap()
        }

        let hero = app.descendants(matching: .any)["settings-machine-hero"].firstMatch
        XCTAssertTrue(hero.exists(within: 10), "Machines hero should appear")
        XCTAssertTrue(poll(10, every: 0.25) { hero.label.contains("herdr 0.9.5") },
                      "Machines hero should display ordinary herdr version (got \(hero.label))")
        XCTAssertFalse(app.descendants(matching: .any)["server-update-card"].firstMatch.exists,
                       "tooOld update card must not appear on ordinary herdr")
        XCTAssertTrue(app.descendants(matching: .any)["settings-ordinary-herdr-link"].firstMatch.exists(within: 5),
                      "quiet link to the HerdrUp version should appear in Machines")
        record(app, "machines")
    }
}
