import XCTest

/// Sleeping (hibernated) agents in the agents list and ChatView, over the `chatview`
/// mock with `HERDR_MOCK_CHAT_SLEEPING=1` (`w9:p1` / `herdr-app` is hibernated with
/// transcript history served while asleep, and `pane.wake` wakes it).
final class SleepingAgentTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func turns(_ chat: XCUIElement) -> Int {
        Int((chat.value as? String ?? "").replacingOccurrences(of: "turns=", with: "")) ?? -1
    }

    func testSleepingAgentShowsStateHistoryAndWakeControl() {
        let app = XCUIApplication.launched(mock: "chatview", environment: [
            "HERDR_MOCK_CHAT_SLEEPING": "1",
            "HERDR_MOCK_STILL": "1",
            "HERDR_STEADY_CARET": "1",
        ])

        // Idle starts collapsed; expand it to reveal the sleeping agent row.
        let idleDisclosure = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
        if idleDisclosure.exists(within: 10), idleDisclosure.value as? String == "collapsed" {
            idleDisclosure.tapToExpand()
        }

        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home list should show herdr-app")

        let sleepingMarker = element(app, "agent-row-sleeping-w9:p1")
        XCTAssertTrue(sleepingMarker.exists(within: 5),
                      "a hibernated agent row should show its Sleeping state")
        XCTAssertTrue(sleepingMarker.label.contains("Sleeping"),
                      "the row marker should announce Sleeping, got: \(sleepingMarker.label)")
        attach(app, "sleeping-agent-list")

        // Opening the sleeping agent must show its ChatView history immediately, with
        // the Sleeping header, inline sleeping note, and Wake button.
        row.tap()

        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "opening a sleeping omp agent should show ChatView")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 },
                      "ChatView should show the sleeping agent's transcript history right away")

        let headerStatus = element(app, "pane-status-sleeping")
        XCTAssertTrue(headerStatus.exists(within: 5),
                      "the ChatView header should show the Sleeping status")

        let sleepingNote = element(app, "chat-sleeping-note")
        XCTAssertTrue(sleepingNote.exists(within: 5),
                      "ChatView should show the inline sleeping note")
        XCTAssertTrue(sleepingNote.label.contains("Sleeping"),
                      "the inline note should mention Sleeping, got: \(sleepingNote.label)")
        XCTAssertTrue(sleepingNote.label.contains("Sending a message wakes it."),
                      "the inline note should explain that sending a message wakes it, got: \(sleepingNote.label)")

        let wakeButton = app.buttons["chat-wake-button"].firstMatch
        XCTAssertTrue(wakeButton.exists(within: 5),
                      "ChatView should show a Wake button for a sleeping agent")
        attach(app, "sleeping-agent-chat")

        // Tapping Wake calls pane.wake and clears the sleeping note once awake.
        wakeButton.tap()
        XCTAssertTrue(poll(8, every: 0.3) { !sleepingNote.exists },
                      "waking the agent should clear the inline sleeping note")
        attach(app, "sleeping-agent-awake")
    }
}
