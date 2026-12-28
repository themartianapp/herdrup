import XCTest

/// "Approve a browser?" (web owner access I1, approval-flow option D) over the account mock
/// (`HERDR_SCREENSHOT_MOCK=account`, `HERDR_MOCK_ACCOUNT_APPROVAL=1`, App/AccountMock.swift): a
/// browser asks while the app is open, this device claims it, the browser reveals, and the test
/// types the code the mock browser shows (`fixture-browser-code`). The real `BrowserApproval` and
/// `WebAccessApproval` run against the mock service; the machines are `OwnerAccessMock`'s
/// ("fleet-hel1" admits browsers, "Mac Studio" needs a herdr update).
final class WebAccessApprovalUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testApprovingABrowserWithItsCodeGrantsTheMachines() throws {
        let app = try launch()
        let sheet = app.descendants(matching: .any)["web-approve-sheet"]
        XCTAssertTrue(sheet.exists(within: 20), "the sheet opens by itself when a browser asks")
        XCTAssertTrue(app.staticTexts["Approve a browser?"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["web-approve-terminal-warning"].exists(within: 3),
                      "terminal is the default access, and its warning shows while it is chosen")
        let approve = app.buttons["web-approve-approve"]
        XCTAssertFalse(approve.isEnabled, "no approval before the code")

        let code = browserCode(app)
        let field = app.textFields["web-approve-code"]
        XCTAssertTrue(field.waitForHittable(timeout: 10), "the code field opens once the browser shows its code")
        field.tap()
        field.typeText(code == "0000" ? "1111" : "0000")
        let error = app.descendants(matching: .any)["web-approve-error"]
        XCTAssertTrue(error.exists(within: 5), "a wrong code says so")
        XCTAssertTrue(error.label.contains("2 tries left"), error.label)
        attach(app, "web-approve-wrong-code")

        field.typeText(code)
        XCTAssertTrue(app.descendants(matching: .any)["web-approve-matched"].exists(within: 5))
        XCTAssertTrue(approve.isEnabled)

        // The rows open in place: Access shows the choice, and Chat only hides the warning.
        app.buttons["web-approve-row-access"].tap()
        let chatOnly = app.buttons["web-approve-scope-Chat only"]
        XCTAssertTrue(chatOnly.waitForHittable(timeout: 3))
        chatOnly.tap()
        XCTAssertTrue(app.descendants(matching: .any)["web-approve-terminal-warning"].gone(within: 3))
        app.buttons["web-approve-row-for"].tap()
        let week = app.buttons["web-approve-length-7 days"]
        XCTAssertTrue(week.waitForHittable(timeout: 3))
        week.tap()
        attach(app, "web-approve-matched")

        approve.tap()
        let result = app.descendants(matching: .any)["web-approve-result"]
        XCTAssertTrue(result.exists(within: 15), "the approval reports what each machine did")
        XCTAssertTrue(result.label.contains("fleet-hel1"), result.label)
        XCTAssertTrue(result.label.contains("Mac Studio needs a herdr update"), result.label)
        attach(app, "web-approve-approved")
        app.buttons["web-approve-done"].tap()
        XCTAssertTrue(sheet.gone(within: 5))
    }

    func testDenyClosesTheSheet() throws {
        let app = try launch()
        let sheet = app.descendants(matching: .any)["web-approve-sheet"]
        XCTAssertTrue(sheet.exists(within: 20))
        let deny = app.buttons["web-approve-deny"]
        XCTAssertTrue(deny.waitForHittable(timeout: 5))
        deny.tap()
        XCTAssertTrue(sheet.gone(within: 8), "a denial taken by the service closes the sheet")
    }

    /// Deny tapped while this device is still claiming the request (`HERDR_MOCK_CLAIM`): the
    /// browser is told no once the claim is through, and only then does the sheet close.
    func testDenyDuringTheClaimReachesTheService() throws {
        let app = try launch(claim: "slow")
        let sheet = app.descendants(matching: .any)["web-approve-sheet"]
        XCTAssertTrue(sheet.exists(within: 20))
        let deny = app.buttons["web-approve-deny"]
        XCTAssertTrue(deny.waitForHittable(timeout: 5))
        deny.tap()
        XCTAssertTrue(sheet.gone(within: 20), "the denial closes the sheet")
        let denied = app.descendants(matching: .any).matching(identifier: "fixture-request-state")
            .matching(NSPredicate(format: "label == 'denied'")).firstMatch
        XCTAssertTrue(denied.exists(within: 5), "the service has the denial")
    }

    /// The claim can't reach the service, so neither can the denial: the sheet stays and says so.
    func testDenyDuringAFailedClaimSaysWhy() throws {
        let app = try launch(claim: "unreachable")
        let deny = app.buttons["web-approve-deny"]
        XCTAssertTrue(deny.exists(within: 20))
        XCTAssertTrue(deny.waitForHittable(timeout: 5))
        deny.tap()
        let ended = app.descendants(matching: .any)["web-approve-ended"]
        XCTAssertTrue(ended.exists(within: 20), "the sheet stays open")
        XCTAssertEqual(ended.label, "The HerdrUp account service can't be reached.")
        attach(app, "web-approve-deny-unreachable")
    }

    // MARK: Helpers

    private func launch(claim: String? = nil) throws -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "account"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_SIGNED_IN"] = "1"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_APPROVAL"] = "1"
        app.launchEnvironment["HERDR_MOCK_CLAIM"] = claim
        app.launchArguments += ["-dev.herdr.savedHosts.v1", "<5b5d>", "-dev.herdr.sharedMachines.v1", "<5b5d>"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }
        return app
    }

    /// The code the mock browser shows, once this device has claimed the request.
    private func browserCode(_ app: XCUIApplication) -> String {
        let fixture = app.descendants(matching: .any)["fixture-browser-code"]
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if fixture.exists, fixture.label.count == 4, fixture.label.allSatisfy(\.isNumber) { return fixture.label }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("the mock browser never showed a code")
        return ""
    }
}
