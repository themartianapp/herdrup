import UIKit
import XCTest

/// What the Topics tests (`TopicsTests`, `TopicsWideTests`) share.
class TopicsTestCase: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// `HERDR_MOCK_STILL` and `HERDR_STEADY_CARET`, as `ChatViewTests`: nothing animates
    /// forever, so XCUITest's idle wait finishes.
    func launch(_ mock: String, topics: Bool = true, _ environment: [String: String] = [:]) -> XCUIApplication {
        var base = ["HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1"]
        if topics { base["HERDR_MOCK_TOPICS"] = "1" }
        return XCUIApplication.launched(mock: mock, environment: base.merging(environment) { _, new in new })
    }

    func openHerdrApp(_ app: XCUIApplication) {
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
    }

    func openTopics(_ app: XCUIApplication) -> XCUIElement {
        let segment = app.buttons["chat-switch-topics"]
        XCTAssertTrue(segment.exists(within: 12), "an omp agent with topics should offer Topics")
        segment.tap()
        let view = app.otherElements["topics-view"].firstMatch
        XCTAssertTrue(view.exists(within: 8), "Topics should show the agent's topics")
        return view
    }

    /// A topic's chat is open with this title: its header title, an identified static text
    /// (the chat's own container is not reliably an `otherElements` match on iPhone).
    func topicChatOpen(_ title: String, in app: XCUIApplication) -> Bool {
        let header = app.staticTexts["topic-chat-title"].firstMatch
        return poll(10, every: 0.3) { header.exists && header.label == title }
    }

    func row(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons["topic-row-\(id)"].firstMatch
    }

    /// Topics drew its column beside the conversation: only on iPad, and only where the pane
    /// fits both (`topicsSizeClass`: the 320 pt column and 280 pt of conversation). Narrower
    /// (a smaller iPad, a wide Agents sidebar) it lays out as on iPhone, a panel over the Inbox
    /// (post-merge review of #1139). Ask with the topics list showing and no topic open.
    func topicsColumnShown(_ app: XCUIApplication) -> Bool {
        isPad && !app.descendants(matching: .any)["topics-panel-scrim"].firstMatch.exists
    }

    /// Opens a topic and stages the attach sheet's file (`HERDR_MOCK_PICKED_FILE`); its chip.
    func openTopicWithAFile(_ id: String, _ title: String, in app: XCUIApplication) -> XCUIElement {
        openHerdrApp(app)
        _ = openTopics(app)
        let topicRow = row(id, in: app)
        XCTAssertTrue(topicRow.exists(within: 8))
        topicRow.tap()
        XCTAssertTrue(topicChatOpen(title, in: app))
        let paperclip = app.buttons["topic-attach-button"]
        XCTAssertTrue(paperclip.exists(within: 8))
        XCTAssertTrue(poll(10, every: 0.25) { paperclip.isEnabled }, "attach opens once the topics have loaded")
        paperclip.tap()
        let file = app.buttons["composer-attach-file"]
        XCTAssertTrue(file.exists(within: 5))
        file.tap()
        let chip = app.descendants(matching: .any)["topic-attachment"].firstMatch
        XCTAssertTrue(chip.exists(within: 10), "the picked file stages a chip")
        return chip
    }

    /// TopicChat's DEBUG probes (`topic-send-calls`, `topic-gram-posts`): labels.
    func probe(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// How many `gram.post` calls the mock answered, from `topic-gram-posts`.
    func gramPosts(in app: XCUIApplication) -> Int {
        let label = probe("topic-gram-posts", in: app).label
        return label == "none" ? 0 : label.components(separatedBy: "\n").count
    }
}
