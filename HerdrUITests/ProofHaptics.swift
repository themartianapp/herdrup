import XCTest

/// Throwaway: counts the success buzzes around an approval or denial that fails (#1015).
final class ProofHaptics: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testAFailedBrowserApprovalDoesNotBuzzSuccess() {
        let app = launch(["HERDR_MOCK_ACCOUNT_APPROVAL": "1"])
        let code = readCode(app, "fixture-browser-code")
        let field = app.textFields["web-approve-code"]
        XCTAssertTrue(field.waitForHittable(timeout: 10))
        field.tap()
        field.typeText(code)
        XCTAssertTrue(node(app, "web-approve-matched").exists(within: 5))
        XCTAssertTrue(successes(app, 1), "the right code buzzes once")
        app.buttons["web-approve-row-machines"].tap()
        let machine = app.buttons["web-approve-machine-fleet-hel1"]
        XCTAssertTrue(machine.waitForHittable(timeout: 5))
        machine.tap()
        app.buttons["web-approve-approve"].tap()
        XCTAssertTrue(node(app, "web-approve-problem").exists(within: 15), "no machine took it")
        settle()
        attach(app, "proof-browser-approval-failed")
        XCTAssertEqual(node(app, "proof-successes").label, "1", "a failed approval is no success")
    }

    func testAFailedDeviceDenialDoesNotBuzzSuccess() {
        let app = launch(["HERDR_MOCK_ACCOUNT_PAIR": "approver"], ["-proof-deny-fails"])
        let code = readCode(app, "fixture-pair-code")
        let field = app.textFields["pair-approve-code"]
        XCTAssertTrue(field.waitForHittable(timeout: 10))
        field.tap()
        field.typeText(code)
        app.buttons["pair-approve-continue"].tap()
        XCTAssertTrue(node(app, "pair-approve-matched").exists(within: 5))
        XCTAssertTrue(successes(app, 1), "the right code buzzes once")
        app.buttons["pair-approve-deny"].tap()
        XCTAssertTrue(node(app, "pair-approve-problem").exists(within: 15), "the denial failed")
        settle()
        attach(app, "proof-device-denial-failed")
        XCTAssertEqual(node(app, "proof-successes").label, "1", "a failed denial is no success")
    }

    private func launch(_ env: [String: String], _ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "account"
        app.launchEnvironment["HERDR_MOCK_ACCOUNT_SIGNED_IN"] = "1"
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launchArguments += ["-dev.herdr.savedHosts.v1", "<5b5d>", "-dev.herdr.sharedMachines.v1", "<5b5d>"] + arguments
        app.launch()
        return app
    }

    private func node(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.descendants(matching: .any)[id] }

    private func settle() { RunLoop.current.run(until: Date().addingTimeInterval(1.5)) }

    private func successes(_ app: XCUIApplication, _ count: Int) -> Bool {
        for _ in 0..<20 {
            if node(app, "proof-successes").label == "\(count)" { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return false
    }

    private func readCode(_ app: XCUIApplication, _ id: String) -> String {
        for _ in 0..<80 {
            let fixture = node(app, id)
            if fixture.exists, fixture.label.count == 4, fixture.label.allSatisfy(\.isNumber) { return fixture.label }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("\(id) never showed a code")
        return ""
    }
}
