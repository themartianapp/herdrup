import Network
import UIKit
import XCTest

/// Signing omp in from the chat (#1320), on the `chatview` mock with `HERDR_MOCK_SIGNIN`: the
/// choice, each kind of step, what goes wrong, and the message that waits and goes out once.
/// The screenshots are kept to compare with the owner's picture.
final class ChatSignInTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    override func tearDown() { XCUIDevice.shared.orientation = .portrait }

    private static let message = "Sell my bread online"
    private static let claude = "signin-choice-anthropic"
    private static let chatGPT = "signin-choice-openai-codex-device"

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func launch(_ mode: String = "1", port: UInt16? = nil, arguments: [String] = []) -> XCUIApplication {
        var environment = ["HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1", "HERDR_MOCK_COMMANDS": "1",
                           "HERDR_MOCK_SIGNIN": mode]
        environment["HERDR_MOCK_SIGNIN_PORT"] = port.map(String.init)
        let app = XCUIApplication.launched(mock: "chatview", environment: environment, arguments: arguments)
        openAgent("herdr-app", in: app)
        return app
    }

    private func openAgent(_ name: String, in app: XCUIApplication) {
        let row = app.staticTexts[name].firstMatch
        // Every agent rests in this mock, and the "Idle" group starts folded.
        let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
        // An upright iPad folds the list away while a chat is open.
        let showList = app.buttons["Show sidebar"].firstMatch
        XCTAssertTrue(poll(12, every: 0.2) { row.exists || idle.exists || showList.exists },
                      "the home should list its agents, or offer to")
        if !row.exists, !idle.exists { showList.tap() }
        XCTAssertTrue(poll(12, every: 0.2) { row.exists || idle.exists }, "the home should list its agents")
        if !row.exists { idle.tapToExpand() }
        XCTAssertTrue(row.exists(within: 6), "the home should list \(name)")
        row.tap()
        if name == "herdr-app" { XCTAssertTrue(any(app, "chat-view").exists(within: 12), "the chat opens") }
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func box(_ app: XCUIApplication) -> XCUIElement {
        app.textViews["terminal-reply-input"].firstMatch
    }

    private func holds(_ app: XCUIApplication, _ text: String) -> Bool {
        poll(5, every: 0.2) { (self.box(app).value as? String ?? "") == text }
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = (isPad ? "ipad-" : "iphone-") + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func tap(_ app: XCUIApplication, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[id].firstMatch
        XCTAssertTrue(button.exists(within: 8), id, file: file, line: line)
        button.waitForSettledFrame()
        button.tap()
    }

    private func write(_ app: XCUIApplication, _ text: String = ChatSignInTests.message) {
        XCTAssertTrue(box(app).exists(within: 8), "the message box")
        box(app).tap()
        app.typeText(text)
        XCTAssertTrue(holds(app, text), "the message in the box")
        app.buttons["terminal-send-button"].tap()
    }

    /// The bubbles of `message` that omp got.
    private func sent(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat-user-bubble' AND label CONTAINS %@", Self.message))
    }

    private func assertSignedIn(_ app: XCUIApplication, to service: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        let note = any(app, "chat-signed-in")
        XCTAssertTrue(note.exists(within: 20), "the quiet line", file: file, line: line)
        // It comes at once; the model is added when omp has listed what it can use.
        var label = ""
        let complete = poll(10, every: 0.2) {
            label = note.label
            return label.contains("Signed in to \(service), using Claude Opus 5.6")
        }
        XCTAssertTrue(complete, label, file: file, line: line)
        XCTAssertTrue(any(app, "chat-signin").gone(within: 5), "the card is gone", file: file, line: line)
    }

    // MARK: The way back from the sign-in page

    /// What the browser does at the end of a sign-in: it loads the address on this phone.
    private func comeBack(to port: UInt16) -> Bool {
        poll(15, every: 0.5) { Self.load("/callback?code=mock&state=mock", from: port).contains(" 200 ") }
    }

    private final class Answer: @unchecked Sendable { var text = "" }

    private static func load(_ path: String, from port: UInt16) -> String {
        guard let endpoint = NWEndpoint.Port(rawValue: port) else { return "" }
        let connection = NWConnection(host: "127.0.0.1", port: endpoint, using: .tcp)
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        let request = "GET \(path) HTTP/1.1\r\nHost: localhost:\(port)\r\n\r\n"
        connection.start(queue: DispatchQueue(label: "sign-in-page"))
        connection.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
            answer.text = String(decoding: data ?? Data(), as: UTF8.self)
            done.signal()
        }
        let came = done.wait(timeout: .now() + 2) == .success
        connection.cancel()
        return came ? answer.text : ""
    }

    // MARK: -

    func testSigningInToClaudeSendsTheWaitingMessageOnce() {
        let port = UInt16.random(in: 50_000...64_000)
        let app = launch(port: port)
        XCTAssertTrue(any(app, "signin-title").exists(within: 12), "the card")
        for id in [Self.chatGPT, Self.claude, "signin-choice-google", "signin-more"] {
            XCTAssertTrue(app.buttons[id].firstMatch.exists(within: 5), id)
        }
        shot(app, "signin-choice")

        write(app)
        let waiting = any(app, "chat-waiting-caption")
        XCTAssertTrue(waiting.exists(within: 8), "the message waits")
        XCTAssertEqual(waiting.label, "Waits for the sign-in")
        XCTAssertTrue(holds(app, ""), "it left the box")
        shot(app, "signin-waiting-keyboard")

        tap(app, Self.claude)
        XCTAssertTrue(app.buttons["signin-open"].exists(within: 8), "the way to the page")
        let field = app.textFields["signin-field"].firstMatch
        XCTAssertTrue(field.exists(within: 5), "the way by hand stays beside it")
        shot(app, "signin-claude")

        field.tap()
        field.typeText("wrong-code")
        tap(app, "signin-continue")
        XCTAssertTrue(any(app, "signin-problem").exists(within: 8), "it says that the code did not work")
        XCTAssertFalse((field.value as? String ?? "").contains("wrong"), "what was sent is not kept")
        shot(app, "signin-claude-wrong-code")

        tap(app, "signin-open")
        XCTAssertTrue(app.buttons["signin-open"].firstMatch.waitForNotHittable(timeout: 10), "the page covers the card")
        shot(app, "signin-claude-page")
        XCTAssertTrue(comeBack(to: port), "the page's last step reaches the app")

        assertSignedIn(app, to: "Claude")
        XCTAssertTrue(sent(app).firstMatch.exists(within: 12), "the message went out by itself")
        XCTAssertTrue(any(app, "chat-waiting-bubble").gone(within: 8), "and waits no longer")
        XCTAssertFalse(poll(6, every: 0.5) { self.sent(app).count > 1 }, "it went out once")
        shot(app, "signin-done")

        tap(app, "chat-signed-in-change")
        XCTAssertTrue(app.buttons["chat-command-row-anthropic/claude-opus-5-6"].firstMatch.exists(within: 8),
                      "the models")
        shot(app, "signin-change-model")
    }

    func testChatGPTShowsItsCodeAndFinishesByItself() {
        let app = launch()
        tap(app, Self.chatGPT)
        let code = any(app, "signin-code")
        XCTAssertTrue(code.exists(within: 8), "the code to type on the page")
        XCTAssertEqual(code.label, "MOCK-12345")
        XCTAssertFalse(app.textFields["signin-field"].exists, "nothing to type here")
        shot(app, "signin-chatgpt-code")
        assertSignedIn(app, to: "ChatGPT")
    }

    func testChatGPTThatRefusesTheCodeOffersAnotherWay() {
        let app = launch("no-codes")
        tap(app, Self.chatGPT)
        let problem = any(app, "signin-problem")
        XCTAssertTrue(problem.exists(within: 15), "it says what happened")
        XCTAssertTrue(app.buttons["signin-retry"].exists(within: 5), "Try again")
        shot(app, "signin-chatgpt-failed")
        tap(app, "signin-other-way")
        XCTAssertTrue(app.buttons["signin-open"].exists(within: 8), "ChatGPT's page")
        XCTAssertTrue(any(app, "signin-code").gone(within: 5), "without a code")
        tap(app, "signin-another")
        XCTAssertTrue(app.buttons[Self.claude].firstMatch.exists(within: 8), "back to the choice")
    }

    func testAKeyFromTheSearchedList() {
        let app = launch()
        tap(app, "signin-more")
        XCTAssertTrue(any(app, "signin-row-openrouter").exists(within: 8), "the other services")
        shot(app, "signin-more")
        let search = app.textFields["signin-search"].firstMatch
        XCTAssertTrue(search.exists(within: 5), "the search")
        search.tap()
        search.typeText("mist")
        XCTAssertTrue(any(app, "signin-row-openrouter").gone(within: 5), "typing filters")
        shot(app, "signin-search")
        tap(app, "signin-row-mistral")

        let field = app.secureTextFields["signin-field"].firstMatch
        XCTAssertTrue(field.exists(within: 8), "a field that hides the key")
        field.tap()
        field.typeText("wrong-key")
        shot(app, "signin-key")
        tap(app, "signin-continue")
        XCTAssertTrue(any(app, "signin-problem").exists(within: 8), "the key was refused")
        shot(app, "signin-key-refused")

        tap(app, "signin-retry")
        XCTAssertTrue(field.exists(within: 8), "the field again")
        field.tap()
        field.typeText("mock-key")
        tap(app, "signin-continue")
        assertSignedIn(app, to: "Mistral")
    }

    func testGitHubAsksNothingFirst() {
        let app = launch()
        tap(app, "signin-more")
        let search = app.textFields["signin-search"].firstMatch
        XCTAssertTrue(search.exists(within: 5), "the search")
        search.tap()
        search.typeText("github")
        tap(app, "signin-row-github-copilot")
        XCTAssertTrue(any(app, "signin-code").exists(within: 8), "the code, without the company question")
        XCTAssertEqual(any(app, "signin-code").label, "MOCK-GITH")
    }

    func testReopeningTheChatKeepsTheSignInAndTheMessage() {
        let app = launch()
        XCTAssertTrue(any(app, "signin-title").exists(within: 12), "the card")
        write(app)
        XCTAssertTrue(any(app, "chat-waiting-bubble").exists(within: 8), "the message waits")
        tap(app, Self.claude)
        XCTAssertTrue(app.buttons["signin-open"].exists(within: 8), "the sign-in runs")

        if !isPad { app.buttons["Back"].firstMatch.tap() }
        openAgent("keephair", in: app)
        XCTAssertTrue(any(app, "chat-signin").gone(within: 8), "another agent has no card")
        if !isPad { app.buttons["Back"].firstMatch.tap() }
        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.buttons["signin-open"].exists(within: 12), "the same sign-in goes on")
        XCTAssertTrue(any(app, "chat-waiting-bubble").exists(within: 8), "the message still waits")

        tap(app, "chat-waiting-take-back")
        XCTAssertTrue(holds(app, Self.message), "taken back, it is in the box again")
        XCTAssertTrue(any(app, "chat-waiting-bubble").gone(within: 5), "and waits no longer")
        tap(app, "signin-cancel")
        XCTAssertTrue(app.buttons["signin-open"].gone(within: 8), "cancelled")
    }

    /// omp waits for something else, or the machine cannot sign in from here: the terminal can.
    func testTheTerminalIsOfferedWhereTheCardCannotHelp() {
        for mode in ["setup", "old"] {
            let app = launch(mode)
            XCTAssertTrue(app.buttons["signin-terminal"].exists(within: 12), mode)
            XCTAssertFalse(app.buttons[Self.claude].exists, "no choice: \(mode)")
            shot(app, "signin-terminal-\(mode)")
            tap(app, "signin-terminal")
            XCTAssertTrue(any(app, "chat-view").gone(within: 8), "the Terminal opens: \(mode)")
            app.terminate()
        }
    }

    /// The card leaves the message box and the top bar alone: at the largest text, and on its side.
    func testTheCardFitsAtTheLargestTextAndOnItsSide() {
        let app = launch(arguments: ["-chat.fontSize", "24", "-ui.fontScale", "1.4"])
        XCTAssertTrue(any(app, "signin-title").exists(within: 12), "the card")
        assertTheCardFits(app)
        shot(app, "signin-choice-largest-text")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(poll(8, every: 0.2) { app.frame.width > app.frame.height }, "on its side")
        assertTheCardFits(app)
        shot(app, "signin-choice-landscape")
    }

    private func assertTheCardFits(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let card = any(app, "chat-signin")
        XCTAssertTrue(card.exists(within: 5), "the card", file: file, line: line)
        card.waitForSettledFrame()
        XCTAssertGreaterThanOrEqual(card.frame.minY, app.frame.minY, "not past the top", file: file, line: line)
        XCTAssertLessThanOrEqual(card.frame.maxY, box(app).frame.minY + 1, "above the message box",
                                 file: file, line: line)
    }
}
