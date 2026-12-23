import UIKit
import XCTest

/// The one-time GitHub star bar (`GitHubStarPrompt`) on the owner's agents home, over the
/// `chatview` mock with `HERDR_MOCK_STAR_PROMPT` (every other mock run keeps it hidden): it
/// appears after the fifth owner prompt, × ("Not now") removes it, and a relaunch does not
/// bring it back.
final class GitHubStarPromptTests: XCTestCase {
    private let pad = UIDevice.current.userInterfaceIdiom == .pad

    override func setUp() {
        continueAfterFailure = false
    }

    /// Answered at launch so herdr-app takes a reply as a prompt, not as menu keys; not
    /// `HERDR_MOCK_STILL`, so herdr-app stays out of the collapsed Idle section.
    private func launch(_ flag: String, arguments: [String] = []) -> XCUIApplication {
        let env = [
            "HERDR_STEADY_CARET": "1",
            "HERDR_MOCK_CHAT_ANSWERED": "Yes, merge and deploy",
            "HERDR_MOCK_STAR_PROMPT": flag,
        ]
        guard !arguments.isEmpty else {
            return XCUIApplication.launched(mock: "chatview", environment: env)
        }
        let app = XCUIApplication.forUITest()
        app.launchArguments += arguments
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "chatview"
        app.launchEnvironment.merge(env) { _, new in new }
        app.launch()
        if pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }
        return app
    }

    private func openHerdrApp(_ app: XCUIApplication) {
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 10))
    }

    /// iPhone: the pane covers the home, so go back to it. iPad: the roster is beside the pane.
    private func showHome(_ app: XCUIApplication) {
        guard !pad else { return }
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.exists(within: 5))
        back.tap()
        XCTAssertTrue(app.staticTexts["herdr-app"].firstMatch.exists(within: 8))
    }

    private func bar(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["github-star-card"].firstMatch
    }

    /// Types and sends one prompt, then waits for the chat to show it.
    private func sendPrompt(_ text: String, in app: XCUIApplication) {
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 8))
        field.tap()
        field.typeText(text)
        var send: XCUIElement?
        XCTAssertTrue(poll(8, every: 0.3) {
            send = app.buttons.matching(identifier: "terminal-send-button").allElementsBoundByIndex
                .last(where: { $0.isHittableOnScreen && $0.isEnabled })
            return send != nil
        }, "the reply should be sendable")
        send?.tap()
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
        XCTAssertTrue(sent.exists(within: 10), "the chat should show \"\(text)\"")
    }

    /// From a fresh launch: sends five prompts in herdr-app's Chat and returns to the home,
    /// where the bar must now show.
    private func showBarAfterFivePrompts(_ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["herdr-app"].firstMatch.exists(within: 12))
        XCTAssertFalse(bar(app).exists, "a fresh install shows no bar")
        openHerdrApp(app)
        for n in 1...4 {
            sendPrompt("Star prompt check \(n)", in: app)
            XCTAssertFalse(bar(app).exists, "no bar after \(n) prompts")
        }
        sendPrompt("Star prompt check 5", in: app)
        showHome(app)
        XCTAssertTrue(bar(app).exists(within: 5), "the fifth prompt shows the bar on the agents home")
    }

    func testBarAppearsAfterFivePromptsAndNotNowRetiresIt() {
        let app = launch("1")
        showBarAfterFivePrompts(app)
        let star = app.buttons["github-star-card-star"]
        let notNow = app.buttons["github-star-card-not-now"]
        XCTAssertTrue(star.isHittableOnScreen, "Star should be tappable over the list")
        XCTAssertEqual(star.label, "Star on GitHub")
        XCTAssertEqual(notNow.label, "Not now")
        attach(app, "github-star-bar")

        notNow.tap()
        XCTAssertTrue(bar(app).gone(within: 5), "Not now removes the bar")
        app.terminate()

        let again = launch("keep")
        XCTAssertTrue(again.staticTexts["herdr-app"].firstMatch.exists(within: 12))
        XCTAssertFalse(bar(again).exists, "the answer survives a relaunch")
        openHerdrApp(again)
        sendPrompt("Star prompt check 6", in: again)
        showHome(again)
        XCTAssertFalse(bar(again).exists, "another prompt does not bring it back")
        again.terminate()
    }

    /// The iPad sidebar is 320 pt, so the capsule is under `GitHubStarPromptCard.compactWidth`:
    /// the star circle goes, the text starts 16 pt in, and the title keeps its one full line
    /// clear of the Star pill. The title never ellipsizes (no line limit), so "truncated"
    /// here means pushed past the pill or the capsule, or wrapped onto a second line.
    func testBarFitsTheIPadSidebar() throws {
        try XCTSkipUnless(pad, "the 320 pt sidebar is iPad only")
        let app = launch("1", arguments: ["-ui.sidebarWidth", "320"])
        showBarAfterFivePrompts(app)
        let card = bar(app)
        let title = app.staticTexts["github-star-card-title"]
        let subtitle = app.staticTexts["github-star-card-subtitle"]
        let star = app.buttons["github-star-card-star"]
        XCTAssertTrue(title.exists(within: 3))
        XCTAssertEqual(title.label, "Enjoying HerdrUp?", "the full title is exposed")
        XCTAssertEqual(subtitle.label, "Star it on GitHub")
        attach(app, "github-star-bar-ipad")

        XCTAssertLessThan(card.frame.width, 340, "the sidebar bar is the compact one: \(card.frame)")
        XCTAssertTrue(card.frame.contains(title.frame), "title \(title.frame) inside the bar \(card.frame)")
        XCTAssertLessThanOrEqual(title.frame.maxX, star.frame.minX, "title \(title.frame) clear of Star \(star.frame)")
        XCTAssertLessThan(title.frame.height, subtitle.frame.height * 1.5,
                          "the title stays on one line: \(title.frame) vs subtitle \(subtitle.frame)")
        XCTAssertEqual(title.frame.minX - card.frame.minX, 16, accuracy: 2,
                       "without the star circle the text starts 16 pt in")
        app.terminate()
    }
}
