import XCTest

/// Verifies the MCP approval sheet (`herdrup://mcp-connect`) with 100 agents across machines:
/// keeps the list scrollable with the software keyboard open, scrolls all the way to the 100th
/// agent, selects it, enters the code, and approves.
final class McpConnectUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testApprovalSheetScrolls100AgentsWithKeyboardOpenAndApproves() throws {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "account"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_SIGNED_IN"] = "1"
        app.launchEnvironment["HERDR_MOCK_MCP_CONNECT"] = "100"
        app.launchArguments += ["-dev.herdr.savedHosts.v1", "<5b5d>", "-dev.herdr.sharedMachines.v1", "<5b5d>"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }

        let sheet = app.descendants(matching: .any)["mcp-connect-sheet"]
        XCTAssertTrue(sheet.exists(within: 20), "MCP approval sheet should open")
        XCTAssertTrue(app.staticTexts["Connect Claude?"].exists(within: 5))
        XCTAssertTrue(app.descendants(matching: .any)["mcp-connect-host"].exists)

        let approve = app.buttons["mcp-connect-approve"]
        XCTAssertFalse(approve.isEnabled, "nothing is preselected, so Approve starts disabled")

        // Open keyboard by focusing the code field and typing the code.
        let codeField = app.textFields["mcp-connect-code"]
        XCTAssertTrue(codeField.waitForHittable(timeout: 5))
        codeField.tap()
        codeField.typeText("abcd-2345")

        // Scroll to the 100th agent while the keyboard is open.
        let scroll = app.scrollViews["mcp-connect-scroll"]
        let lastAgent = app.buttons["mcp-agent-m2-term-100"]
        var swipes = 0
        while !lastAgent.waitForHittable(timeout: 0.5), swipes < 25 {
            scroll.swipeUp(velocity: .fast)
            swipes += 1
        }
        XCTAssertTrue(lastAgent.waitForHittable(timeout: 5), "100th agent must be reachable by scrolling")

        lastAgent.tap()
        XCTAssertTrue(approve.isEnabled, "Approve should enable once code is entered and an agent is selected")

        approve.tap()
        XCTAssertTrue(sheet.gone(within: 10), "Approving should dismiss the sheet")
    }

    func testApprovesAgentOnMachineBehindASavedOne() throws {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "account"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_SIGNED_IN"] = "1"
        app.launchEnvironment["HERDR_MOCK_MCP_CONNECT"] = "4"
        app.launchArguments += ["-dev.herdr.savedHosts.v1", "<5b5d>", "-dev.herdr.sharedMachines.v1", "<5b5d>"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }

        let sheet = app.descendants(matching: .any)["mcp-connect-sheet"]
        XCTAssertTrue(sheet.exists(within: 20), "MCP approval sheet should open")
        let codeField = app.textFields["mcp-connect-code"]
        XCTAssertTrue(codeField.waitForHittable(timeout: 5))
        codeField.tap()
        codeField.typeText("abcd-2345")

        let scroll = app.scrollViews["mcp-connect-scroll"]
        let agent = app.buttons["mcp-agent-m1/garden-pi-term-1"]
        var swipes = 0
        while !agent.waitForHittable(timeout: 0.5), swipes < 10 {
            scroll.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(agent.waitForHittable(timeout: 5), "the agent behind Work Mac must be reachable by scrolling")
        XCTAssertTrue(app.staticTexts["Garden Pi"].exists)
        agent.tap()

        let approve = app.buttons["mcp-connect-approve"]
        XCTAssertTrue(approve.isEnabled)
        approve.tap()
        XCTAssertTrue(sheet.gone(within: 10), "Approving should dismiss the sheet")
    }

    /// Edit agents finds a machine the connection does not have by its name, and Save adds it.
    func testEditAgentsFindsAndAddsAMachineByItsName() throws {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "account"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_SIGNED_IN"] = "1"
        app.launchEnvironment["HERDR_MOCK_MCP_CONNECT"] = "10"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_FEATURES"] = "native_sign_in,devices,statements,sync,delete,mcp_connections"
        app.launchArguments += ["-dev.herdr.savedHosts.v1", "<5b5d>", "-dev.herdr.sharedMachines.v1", "<5b5d>"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }

        let approval = app.descendants(matching: .any)["mcp-connect-sheet"]
        XCTAssertTrue(approval.exists(within: 20), "the mock opens the approval sheet")
        app.buttons["mcp-connect-deny"].tap()
        XCTAssertTrue(approval.gone(within: 10))

        let settings = app.buttons["fixture-open-settings"]
        XCTAssertTrue(settings.waitForHittable(timeout: 15))
        settings.tap()
        let aiApps = app.buttons["settings-ai-apps"]
        var swipes = 0
        while !aiApps.waitForHittable(timeout: 2), swipes < 5 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(aiApps.waitForHittable(timeout: 2), "Settings lists AI apps")
        aiApps.tap()
        let edit = app.buttons["settings-mcp-agents-cid-mock-1"]
        XCTAssertTrue(edit.waitForHittable(timeout: 10))
        XCTAssertFalse(app.staticTexts["Garden Pi · 1 agent"].exists)
        edit.tap()

        let search = app.textFields["mcp-edit-search-field"]
        XCTAssertTrue(search.waitForHittable(timeout: 10))
        XCTAssertEqual(app.buttons["mcp-edit-agent-m1-term-1"].value as? String, "selected")
        attach(app, "mcp-edit-open")
        search.tap()
        search.typeText("garden")
        let sprinkler = app.buttons["mcp-edit-agent-m1/garden-pi-term-1"]
        XCTAssertTrue(sprinkler.waitForHittable(timeout: 5), "the machine's name finds its agents")
        XCTAssertTrue(app.buttons["mcp-edit-agent-m1-term-1"].gone(within: 5))
        XCTAssertTrue(app.staticTexts["2 asleep. Wake them to share."].exists)
        sprinkler.tap()
        XCTAssertEqual(sprinkler.value as? String, "selected")
        // The picture is for the check mark itself, which fades in with the button's release.
        Thread.sleep(forTimeInterval: 1)
        attach(app, "mcp-edit-before-save")

        let save = app.buttons["mcp-edit-save"]
        XCTAssertTrue(save.waitForHittable(timeout: 5))
        save.tap()
        XCTAssertTrue(save.gone(within: 10), "saving closes the sheet")
        XCTAssertTrue(app.staticTexts["Garden Pi · 1 agent"].exists(within: 10), "the connection has the machine")
        attach(app, "mcp-edit-after-save")
    }
}
