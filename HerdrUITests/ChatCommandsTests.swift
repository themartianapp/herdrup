import UIKit
import XCTest

/// omp's "/" commands in the chat (#1321), on the `chatview` mock with `HERDR_MOCK_COMMANDS`:
/// the list above the message box, the model and level steps, the answers, and the keys of a
/// hardware keyboard. The screenshots are kept to compare with the owner's picture.
final class ChatCommandsTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func launch(commands: String? = "1", arguments: [String] = []) -> XCUIApplication {
        var environment = ["HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1"]
        environment["HERDR_MOCK_COMMANDS"] = commands
        let app = XCUIApplication.launched(mock: "chatview", environment: environment, arguments: arguments)
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        XCTAssertTrue(any(app, "chat-view").exists(within: 12), "the chat opens")
        return app
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func row(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.buttons["chat-command-row-" + id].firstMatch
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

    /// The list's drawn bottom edge stands 8 pt above the box's drawn top edge. Measured on the
    /// edges themselves: the box's own element reports the list's frame as part of its own.
    private func assertTheListStandsAboveTheBox(_ app: XCUIApplication, file: StaticString = #filePath,
                                                line: UInt = #line) {
        let list = any(app, "chat-commands-bottom"), card = any(app, "composer-card-top")
        XCTAssertTrue(list.exists(within: 5), "the list's bottom edge", file: file, line: line)
        XCTAssertTrue(card.exists(within: 5), "the box's top edge", file: file, line: line)
        // The keyboard may still be moving both.
        card.waitForSettledFrame()
        XCTAssertEqual(card.frame.minY - list.frame.maxY, 8, accuracy: 1, "the gap between list and box",
                       file: file, line: line)
    }

    private func openList(_ app: XCUIApplication) {
        let button = app.buttons["chat-commands-button"]
        XCTAssertTrue(button.exists(within: 12), "the / button, before an empty box")
        button.tap()
        XCTAssertTrue(holds(app, "/"), "the button types the slash")
        XCTAssertTrue(row(app, "model").exists(within: 8), "the list opens")
    }

    func testSwitchingTheModelAndRenaming() {
        let app = launch()
        openList(app)
        XCTAssertTrue(app.buttons["chat-commands-button"].gone(within: 5), "text in the box hides the button")
        XCTAssertLessThan(row(app, "model").frame.minY, row(app, "compact").frame.minY, "the useful ones lead")
        shot(app, "commands-list")
        assertTheListStandsAboveTheBox(app)

        app.typeText("mod")
        XCTAssertTrue(row(app, "compact").gone(within: 5), "typing filters")
        row(app, "model").tap()
        XCTAssertTrue(holds(app, "/model "), "the next step")
        XCTAssertTrue(row(app, "anthropic/claude-opus-5-6").isSelected, "the model in use is ticked")
        shot(app, "commands-models")

        app.typeText("gpt")
        XCTAssertTrue(row(app, "anthropic/claude-opus-5-6").gone(within: 5), "typing searches the models")
        row(app, "openai/gpt-6").tap()
        let note = any(app, "chat-command-switched")
        XCTAssertTrue(note.exists(within: 8), "the switch shows in the chat")
        XCTAssertTrue(note.label.contains("GPT-6"), note.label)
        XCTAssertTrue(app.buttons["chat-commands-button"].exists(within: 5), "the box is empty again")

        openList(app)
        row(app, "effort").tap()
        XCTAssertTrue(row(app, "medium").exists(within: 5), "the levels")
        XCTAssertFalse(row(app, "xhigh").exists, "only those of the new model")
        shot(app, "commands-levels")
        any(app, "chat-commands-back").tap()
        XCTAssertTrue(holds(app, "/"), "back to all commands")

        app.typeText("rename Bakery website")
        XCTAssertTrue(holds(app, "/rename Bakery website"))
        app.buttons["terminal-send-button"].tap()
        XCTAssertTrue(app.staticTexts["Renamed to Bakery website"].firstMatch.exists(within: 8), "omp's answer")
        shot(app, "commands-answer")
    }

    /// At the app's largest text size the list still stands between the top bar and the box, and
    /// its rows stay inside it.
    func testTheListFitsAtTheLargestTextSize() {
        let app = launch(arguments: ["-chat.fontSize", "24", "-ui.fontScale", "1.4"])
        openList(app)
        assertTheListStandsAboveTheBox(app)
        shot(app, "commands-list-largest-text")
        let list = any(app, "chat-commands").frame
        XCTAssertGreaterThanOrEqual(list.minY, app.frame.minY, "not past the top")
        let model = row(app, "model").frame
        XCTAssertTrue(list.insetBy(dx: -1, dy: -1).contains(model), "\(model) in \(list)")
        row(app, "model").tap()
        XCTAssertTrue(row(app, "anthropic/claude-opus-5-6").exists(within: 5), "the models")
        shot(app, "commands-models-largest-text")
    }

    func testAWindowCommandOffersTheTerminalAndATapOutsideCloses() {
        let app = launch()
        openList(app)
        app.typeText("ex")
        XCTAssertTrue(row(app, "model").gone(within: 5), "a short list leaves room above it")
        XCTAssertTrue(any(app, "chat-commands-outside").exists)
        any(app, "chat-commands").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: -24)).tap()
        XCTAssertTrue(any(app, "chat-commands").gone(within: 5), "a tap outside closes the list")
        XCTAssertTrue(holds(app, "/ex"), "and leaves the text")

        app.typeText("t")
        XCTAssertTrue(row(app, "extensions").exists(within: 5), "typing opens it again")
        row(app, "extensions").tap()
        let open = app.buttons["chat-command-open-terminal"]
        XCTAssertTrue(open.exists(within: 8), "the way to a command that only works there")
        shot(app, "commands-window")
        open.tap()
        XCTAssertTrue(any(app, "chat-view").gone(within: 8), "the Terminal opens")
    }

    func testACommandThatStopsTheAnswerAsksFirst() {
        let app = launch(commands: "working")
        openList(app)
        app.typeText("comp")
        row(app, "compact").tap()
        let confirm = app.buttons["chat-command-confirm"]
        XCTAssertTrue(confirm.exists(within: 5), "it asks before it stops the answer")
        shot(app, "commands-question")
        app.buttons["chat-command-cancel"].tap()
        XCTAssertTrue(confirm.gone(within: 5))
        XCTAssertFalse(app.staticTexts["Made room"].exists, "nothing ran")

        app.typeText("act")
        app.buttons["terminal-send-button"].tap()
        XCTAssertTrue(confirm.exists(within: 5), "Send asks too")
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Made room"].firstMatch.exists(within: 8), "confirmed, it runs")
        XCTAssertTrue(holds(app, ""), "and the box is empty")
    }

    func testHardwareKeys() {
        let app = launch()
        openList(app)
        app.pressHardwareKey(.escape)
        XCTAssertTrue(any(app, "chat-commands").gone(within: 5), "Escape closes the list")
        XCTAssertTrue(holds(app, "/"), "and leaves the text")

        app.typeText("eff")
        XCTAssertTrue(row(app, "effort").exists(within: 5))
        app.pressHardwareKey(.tab)
        XCTAssertTrue(holds(app, "/effort "), "Tab completes the name")
        // From High, the level in use, up to Medium.
        app.pressHardwareKey(.upArrow)
        app.pressHardwareKey(.returnKey)
        let note = any(app, "chat-command-switched")
        XCTAssertTrue(note.exists(within: 8), "Return picks")
        XCTAssertTrue(note.label.contains("Medium"), note.label)
    }

    func testAServerWithoutCommandsShowsNoButton() {
        let app = launch(commands: nil)
        XCTAssertTrue(box(app).exists(within: 8))
        XCTAssertFalse(app.buttons["chat-commands-button"].exists(within: 3))
    }
}
