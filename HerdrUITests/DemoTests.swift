import XCTest

/// Walks the simplified first screen and the self-contained offline demo end to end:
/// first screen -> demo agent list -> demo chat -> answering the pending question ->
/// sending a message and receiving the invented reply -> leaving demo in one tap.
final class DemoTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    func testFirstScreenAndOfflineDemoWalkthrough() {
        let app = XCUIApplication.launched(mock: "onboarding")

        let connect = app.buttons["connect-your-computer"]
        let tryDemo = app.buttons["try-demo"]
        XCTAssertTrue(connect.exists(within: 10), "the first screen should lead with Connect your computer")
        XCTAssertTrue(tryDemo.exists(within: 3), "the first screen should offer Try the demo second")
        XCTAssertFalse(app.descendants(matching: .any)["pairing-prerequisite-tailscale"].exists,
                       "setup prerequisites belong behind Connect your computer, not on the first screen")
        attach(app, "demo-01-first-screen")

        tryDemo.tap()

        XCTAssertTrue(app.descendants(matching: .any)["demo-banner"].exists(within: 10),
                      "demo workspace should be clearly marked as demo")
        let docsRow = agentRow("docs-writer", in: app)
        XCTAssertTrue(docsRow.exists(within: 10), "demo list should show docs-writer waiting for an answer")
        XCTAssertTrue(agentRow("api-server", in: app).exists(within: 5),
                      "demo list should show api-server working")
        // A finished agent rests in the "Idle" group, which starts folded.
        let mobileRow = agentRow("mobile-ui", in: app)
        if !mobileRow.exists {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            XCTAssertTrue(idle.exists(within: 5), "demo list should offer the Idle group")
            idle.tapToExpand()
        }
        XCTAssertTrue(mobileRow.exists(within: 5),
                      "demo list should show mobile-ui done")
        attach(app, "demo-02-agent-list")

        docsRow.tap()
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 10),
                      "opening a demo agent should land in Chat")
        let firstOption = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(firstOption.exists(within: 10),
                      "docs-writer should show its answerable demo question")
        attach(app, "demo-03-demo-chat")

        firstOption.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-chosen"].exists(within: 10),
                      "answering the demo question should record the chosen option")
        XCTAssertFalse(app.buttons["chat-ask-option-0"].exists,
                       "an answered demo question should no longer show option buttons")
        XCTAssertFalse(app.buttons["chat-question-open"].exists,
                       "an answered demo question should no longer show Open question")
        XCTAssertTrue(app.staticTexts["Needs you"].gone(within: 5),
                      "answering the demo question should clear Needs you from the chat header")
        attach(app, "demo-04-answered-question")

        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 8), "the chat composer should be ready after answering")
        field.tap()
        field.typeText("Looks good")
        let send = app.buttons["terminal-send-button"].firstMatch
        XCTAssertTrue(send.waitForHittable(timeout: 5), "the send button should appear once text is typed")
        send.tap()

        let demoReply = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Offline demo reply")).firstMatch
        XCTAssertTrue(demoReply.exists(within: 10),
                      "sending a message in demo should append an invented offline reply")

        // Leave demo in one tap from the Agents list (on iPhone navigate back from Chat first).
        let exitButton = app.buttons["demo-exit-button"]
        if !exitButton.waitForHittable(timeout: 2) {
            let back = app.buttons["Back"].firstMatch
            if back.exists(within: 3) { back.tap() }
        }
        XCTAssertTrue(exitButton.waitForHittable(timeout: 8),
                      "Leave demo should be one tap away from the demo list")
        exitButton.tap()

        XCTAssertTrue(connect.exists(within: 8),
                      "leaving demo should return to the first screen with nothing saved")
        XCTAssertTrue(tryDemo.exists(within: 3))
    }

    func testInviteLinkOpensScanAndPasteChoice() {
        let app = XCUIApplication.launched(mock: "onboarding")

        let inviteLink = app.buttons["have-invite-link"]
        XCTAssertTrue(inviteLink.exists(within: 10),
                      "the first screen should offer a quiet I have an invite link under the two buttons")
        inviteLink.tap()

        XCTAssertTrue(app.buttons["Scan invite"].exists(within: 8),
                      "I have an invite should open the scan/paste choice")
        XCTAssertTrue(app.buttons["Paste invite link"].exists(within: 3)
                      || app.buttons["Paste"].firstMatch.exists,
                      "I have an invite should offer Paste invite link")

        let done = app.buttons["Done"]
        XCTAssertTrue(done.exists(within: 3))
        done.tap()

        let connect = app.buttons["connect-your-computer"]
        XCTAssertTrue(connect.exists(within: 5))
        connect.tap()
        XCTAssertTrue(app.buttons["Scan pairing code"].exists(within: 8))
        XCTAssertFalse(app.buttons["Scan invite"].exists,
                       "invite entries must not be inside Connect your computer")
    }

    private func agentRow(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }
}
