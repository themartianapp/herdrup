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
}
