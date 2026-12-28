import UIKit
import XCTest

/// The Topics switch, topic suggestions and Organise (proposal 3, owner pick 2026-11-22), against
/// the `chatview` (owner, herdr-app) and `guestchat` (guest, llm-opt) mocks with
/// `HERDR_MOCK_TOPICS`, `HERDR_MOCK_TOPICS_SUGGEST` (the Inbox opens with one open suggestion;
/// Organise proposes three topics) and `HERDR_MOCK_TOPICS_SWITCH` (herdr-app lists
/// `topics_enabled: false`). The agent picks the messages; nothing here selects one.
final class TopicSuggestionsTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    /// `still: false` keeps working agents working: keephair (Claude) is listed outside the
    /// collapsed Idle group only while it works, as in `ChatViewTests.testClaudeAgentHasNoSwitch`.
    private func launch(_ mock: String, _ environment: [String: String] = [:], still: Bool = true) -> XCUIApplication {
        var base = ["HERDR_STEADY_CARET": "1", "HERDR_MOCK_TOPICS": "1",
                    "HERDR_MOCK_TOPICS_SUGGEST": "1", "HERDR_MOCK_TOPICS_SWITCH": "1"]
        if still { base["HERDR_MOCK_STILL"] = "1" }
        return XCUIApplication.launched(mock: mock, environment: base.merging(environment) { _, new in new })
    }

    private func any(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func openHerdrApp(_ app: XCUIApplication) {
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list herdr-app")
        row.tap()
    }

    /// Back to the Inbox (the page's Chat view) from an open topic: on iPad the "‹ Inbox" link
    /// in the topic header; on iPhone the topic is its own screen, so "‹ Topics" first, then
    /// the page's Chat switch.
    private func showInbox(_ app: XCUIApplication) {
        let link = app.buttons["topic-inbox-link"]
        if link.exists {
            link.tap()
            return
        }
        let back = app.buttons["topic-back"]
        if back.exists { back.tap() }
        let chat = app.buttons["chat-switch-chat"]
        XCTAssertTrue(chat.exists(within: 6), "the page's switch is back with the topics list")
        chat.tap()
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The suggestion's card, scrolled into view (it closes the newest turn).
    private func suggestionCard(_ id: String, in app: XCUIApplication) -> XCUIElement {
        let card = any(app, "chat-topic-suggestion-\(id)")
        XCTAssertTrue(card.exists(within: 12), "the Inbox shows the agent's suggestion")
        return card
    }

    // MARK: Switch

    /// Long-press herdr-app (idle): Turn on topics, next to Restart agent. It confirms first (it
    /// restarts the agent), then calls `agent.topics.set_enabled`; the list then offers Turn off.
    func testSwitchConfirmsThenTurnsTopicsOn() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_IDLE": "1"])
        // An idle agent sits in the collapsed Idle group.
        let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
        XCTAssertTrue(idle.exists(within: 12))
        idle.tap()
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.exists(within: 12))
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Restart agent"].exists(within: 5))
        let turnOn = app.buttons["Turn on topics"]
        XCTAssertTrue(turnOn.exists, "an omp agent with the capability offers the switch")
        XCTAssertFalse(app.buttons["Turn off topics"].exists)
        turnOn.tap()

        XCTAssertTrue(app.staticTexts["Turn on topics for herdr-app?"].exists(within: 5), "it confirms first")
        XCTAssertTrue(app.staticTexts["herdr restarts it on the omp build with topics. Its conversation and name stay."]
            .exists)
        shot(app, "topics-switch-confirm")
        app.buttons["Restart with topics"].tap()

        let status = any(app, "topics-switch-status")
        XCTAssertTrue(status.exists(within: 10), "the switch shows its progress and result")
        XCTAssertTrue(poll(10, every: 0.3) { status.label.contains("Topics are on for herdr-app.") },
                      "the result: \(status.label)")
        shot(app, "topics-switch-done")

        XCTAssertTrue(poll(10, every: 0.5) {
            row.press(forDuration: 1.0)
            let off = app.buttons["Turn off topics"].exists(within: 3)
            if !off { dismissMenu(of: row, in: app) }
            return off
        }, "the call went through: the agent now lists topics on")
    }

    /// Only omp agents get the switch: keephair is Claude. It must be working to be listed
    /// outside the collapsed Idle group, so this launch is not still.
    func testSwitchIsOnlyForOmpAgents() {
        let app = launch("chatview", still: false)
        let row = any(app, "agent-row-w9:p2")
        XCTAssertTrue(row.exists(within: 12))
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Restart agent"].exists(within: 5))
        XCTAssertFalse(app.buttons["Turn on topics"].exists, "not an omp agent")
        XCTAssertFalse(app.buttons["Turn off topics"].exists)
    }

    /// Long-presses herdr-app until `title` is in its menu (the list reloads after a switch).
    private func menuOffers(_ title: String, row: XCUIElement, in app: XCUIApplication) -> Bool {
        poll(10, every: 0.5) {
            row.press(forDuration: 1.0)
            let shown = app.buttons[title].exists(within: 3)
            if !shown { dismissMenu(of: row, in: app) }
            return shown
        }
    }

    /// Closes `row`'s open long-press menu with a tap on the dimmed backdrop, on the far side of
    /// the row from the menu. `app.tap()` taps mid-screen, where the menu's items are: on macserve
    /// (#805, j_8267f6fa) it chose Restart agent, whose confirmation then stayed over the list.
    private func dismissMenu(of row: XCUIElement, in app: XCUIApplication) {
        let restart = app.buttons["Restart agent"]   // in every agent's menu
        guard restart.exists else { return }
        let screen = app.frame
        let lifted = row.exists ? row.frame : .null
        let anchor = (!lifted.isNull && !lifted.isEmpty && lifted.minY.isFinite && lifted.maxY.isFinite)
            ? lifted
            : restart.frame
        guard !anchor.isNull && !anchor.isEmpty && anchor.minY.isFinite && anchor.maxY.isFinite else { return }
        let y = restart.frame.midY > anchor.midY
            ? (screen.minY + anchor.minY) / 2       // the menu is below the row: tap above it
            : (anchor.maxY + screen.maxY) / 2       // the menu is above the row: tap below it
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: screen.midX, dy: y)).tap()
        XCTAssertTrue(restart.gone(within: 3), "the menu closed without choosing an item")
    }

    /// herdr-app is working: the confirmation offers to wait for its turn. Switch when it's
    /// done sends `when_idle`, herdr holds the switch (`scheduled`), and a notice says so; the
    /// menu then lists the switch as pending.
    func testBusyAgentSwitchesWhenItIsDone() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_BUSY": "1"])
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.exists(within: 12))
        row.press(forDuration: 1.0)
        let turnOn = app.buttons["Turn on topics"]
        XCTAssertTrue(turnOn.exists(within: 5))
        turnOn.tap()

        XCTAssertTrue(app.staticTexts["Turn on topics for herdr-app?"].exists(within: 5), "it confirms first")
        XCTAssertTrue(app.buttons["Switch now"].exists, "a working agent can still switch at once")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Stops what it's doing"))
            .firstMatch.exists, "Switch now says it cuts the turn")
        XCTAssertFalse(app.buttons["Restart with topics"].exists)
        shot(app, "topics-switch-busy-confirm")
        app.buttons["Switch when it's done"].tap()

        let status = any(app, "topics-switch-status")
        XCTAssertTrue(status.exists(within: 10))
        XCTAssertTrue(poll(10, every: 0.3) { status.label.contains("Topics will turn on when herdr-app finishes") },
                      "the notice: \(status.label)")
        // Owner picks 2026-11-24 item 16: a capsule 12 pt above the tab bar, which stays in sight.
        let cancel = app.buttons["topics-switch-cancel"]
        XCTAssertTrue(cancel.exists, "a held switch can be cancelled from the notice")
        // An iPhone test (the iphone-app shard): the system tab bar must be there to measure.
        let tabBar = app.tabBars.firstMatch
        XCTAssertTrue(tabBar.exists, "the iPhone home has its tab bar")
        XCTAssertTrue(tabBar.isHittableOnScreen, "the notice leaves the tab bar in sight")
        XCTAssertLessThanOrEqual(cancel.frame.maxY, tabBar.frame.minY, "the notice sits above the tab bar")
        XCTAssertLessThanOrEqual(status.frame.maxY, tabBar.frame.minY, "the notice sits above the tab bar")
        shot(app, "topics-switch-scheduled")

        // herdrup#842: each tab draws its own copy of the notice, and leaving one must not
        // clear the result. Gram shows the same notice, and so does Agents again.
        let held = "Topics will turn on when herdr-app finishes"
        tabBar.buttons["Gram"].tap()
        XCTAssertTrue(poll(3, every: 0.3) { status.exists && status.label.contains(held) },
                      "Gram shows the held switch too")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(status.exists, "leaving the Agents tab left the result in place")
        tabBar.buttons["Agents"].tap()
        XCTAssertTrue(poll(3, every: 0.3) { status.exists && status.label.contains(held) },
                      "back on Agents, the notice still says so")
        XCTAssertTrue(row.exists(within: 6))
        XCTAssertTrue(menuOffers("Cancel pending switch", row: row, in: app), "the switch waits for the turn")
        XCTAssertTrue(app.buttons["Topics switch pending"].exists)
        XCTAssertFalse(app.buttons["Turn on topics"].exists)
    }

    /// Switch now sends `when_idle: false`: the mock then switches a working agent at once.
    func testBusyAgentSwitchNowSwitchesAtOnce() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_BUSY": "1"])
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.exists(within: 12))
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Turn on topics"].exists(within: 5))
        app.buttons["Turn on topics"].tap()
        let now = app.buttons["Switch now"]
        XCTAssertTrue(now.exists(within: 5))
        now.tap()

        let status = any(app, "topics-switch-status")
        XCTAssertTrue(status.exists(within: 10))
        XCTAssertTrue(poll(10, every: 0.3) { status.label.contains("Topics are on for herdr-app.") },
                      "not scheduled: \(status.label)")
        XCTAssertTrue(menuOffers("Turn off topics", row: row, in: app), "topics went on at once")
        XCTAssertFalse(app.buttons["Topics switch pending"].exists)
    }

    /// A pending switch shows as a disabled line with Cancel pending switch, which sends the
    /// agent's current state and drops it.
    func testPendingSwitchShowsAndCancels() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_BUSY": "1", "HERDR_MOCK_TOPICS_SWITCH_PENDING": "1"])
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.exists(within: 12))
        row.press(forDuration: 1.0)
        let pending = app.buttons["Topics switch pending"]
        XCTAssertTrue(pending.exists(within: 5), "the menu says a switch is pending")
        XCTAssertFalse(pending.isEnabled, "the pending line is not an action")
        XCTAssertFalse(app.buttons["Turn on topics"].exists)
        shot(app, "topics-switch-pending-menu")
        app.buttons["Cancel pending switch"].tap()

        let status = any(app, "topics-switch-status")
        XCTAssertTrue(status.exists(within: 10))
        XCTAssertTrue(poll(10, every: 0.3) { status.label.contains("Pending topics switch cancelled for herdr-app.") },
                      "the result: \(status.label)")
        XCTAssertTrue(menuOffers("Turn on topics", row: row, in: app), "nothing pending; topics still off")
        XCTAssertFalse(app.buttons["Topics switch pending"].exists)
    }

    /// A herdr without `agent_topics_switch_when_idle` ignores `when_idle` and restarts at once:
    /// a working agent's confirmation offers only Switch now (and Cancel), and nothing is pending.
    func testBusyAgentOnOlderServerOffersOnlySwitchNow() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_BUSY": "1",
                                      "HERDR_MOCK_TOPICS_SWITCH_NO_WHEN_IDLE": "1"])
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.exists(within: 12))
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Turn on topics"].exists(within: 5))
        XCTAssertFalse(app.buttons["Topics switch pending"].exists)
        app.buttons["Turn on topics"].tap()

        let now = app.buttons["Switch now"]
        XCTAssertTrue(now.exists(within: 5), "a working agent still gets the warning choice")
        XCTAssertFalse(app.buttons["Switch when it's done"].exists, "an older herdr cannot wait")
        XCTAssertFalse(app.buttons["Restart with topics"].exists)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Stops what it's doing"))
            .firstMatch.exists)
        shot(app, "topics-switch-busy-old-server")
        now.tap()

        let status = any(app, "topics-switch-status")
        XCTAssertTrue(status.exists(within: 10))
        XCTAssertTrue(poll(10, every: 0.3) { status.label.contains("Topics are on for herdr-app.") },
                      "switched at once: \(status.label)")
        XCTAssertTrue(menuOffers("Turn off topics", row: row, in: app))
        XCTAssertFalse(app.buttons["Topics switch pending"].exists)
        XCTAssertFalse(app.buttons["Cancel pending switch"].exists)
    }

    /// The collapsed Idle group, opened; herdr-app is listed there once it is idle.
    private func openIdleGroup(_ app: XCUIApplication) {
        let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
        XCTAssertTrue(idle.exists(within: 10))
        idle.tap()
    }

    /// herdrup#802: herdr applies the held switch when herdr-app goes idle. The status event
    /// says nothing of topics, and with the event stream open agent.list is re-fetched only
    /// every 30 s, so the app reloads the row itself: its menu offers Turn off topics, and no
    /// longer Cancel pending switch (which would switch the agent straight back).
    func testAppliedPendingSwitchLeavesTheMenuWhenTheAgentGoesIdle() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_BUSY": "1", "HERDR_MOCK_TOPICS_SWITCH_PENDING": "1",
                                      "HERDR_MOCK_TOPICS_SWITCH_APPLY_AFTER": "12"])
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.waitForHittable(timeout: 12), "herdr-app's row must show")
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Topics switch pending"].exists(within: 5), "pending while it works")
        dismissMenu(of: row, in: app)

        XCTAssertTrue(poll(20, every: 0.3) { !row.exists }, "it goes idle, into the collapsed Idle group")
        openIdleGroup(app)
        // The row exists while the Idle group is still opening, with no frame yet; pressing it
        // then raised "point.x != INFINITY" (#1069 iphone-terminal, 2026-12-04 07:56).
        XCTAssertTrue(row.waitForHittable(timeout: 5), "the row must show in the opened Idle group")
        row.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Turn off topics"].exists(within: 5), "herdr applied it: topics are on")
        XCTAssertFalse(app.buttons["Cancel pending switch"].exists, "nothing is pending any more")
        XCTAssertFalse(app.buttons["Topics switch pending"].exists)
        shot(app, "topics-switch-applied-at-idle")
    }

    /// herdrup#802: herdr applied the held switch and nothing told the app yet, so the row
    /// still offers Cancel pending switch. Cancel reads the agent first and sends nothing: the
    /// banner says the switch already happened, and topics stay on.
    func testCancelAfterTheSwitchWasAppliedSendsNothing() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SWITCH_BUSY": "1", "HERDR_MOCK_TOPICS_SWITCH_PENDING": "1",
                                      "HERDR_MOCK_TOPICS_SWITCH_APPLY_AFTER": "4",
                                      "HERDR_MOCK_TOPICS_SWITCH_APPLY_SILENT": "1"])
        let row = any(app, "agent-row-w9:p1")
        XCTAssertTrue(row.exists(within: 12))
        // herdr applies the switch with no event; the next list is ~30 s away.
        Thread.sleep(forTimeInterval: 6)
        row.press(forDuration: 1.0)
        let cancel = app.buttons["Cancel pending switch"]
        XCTAssertTrue(cancel.exists(within: 5), "the listed row is stale")
        cancel.tap()

        let status = any(app, "topics-switch-status")
        XCTAssertTrue(status.exists(within: 10))
        XCTAssertTrue(poll(10, every: 0.3) {
            status.label.contains("The topics switch for herdr-app already happened: topics are on.")
        }, "nothing sent: \(status.label)")
        shot(app, "topics-switch-cancel-after-apply")
        XCTAssertTrue(poll(10, every: 0.3) { !row.exists }, "the reload lists it idle")
        openIdleGroup(app)
        XCTAssertTrue(menuOffers("Turn off topics", row: row, in: app), "topics stayed on: no switch back")
        XCTAssertFalse(app.buttons["Cancel pending switch"].exists)
    }

    // MARK: Suggestion in the Inbox

    /// The Inbox marks where the subject began and asks at the suggestion: title, reason, how
    /// many messages come along, Start and Not now. Start opens the topic; back in the Inbox
    /// the card is one line, "Continued in topic <title>", which opens it again.
    func testStartOpensTheTopicAndLeavesANoteInTheInbox() {
        let app = launch("chatview")
        openHerdrApp(app)
        let card = suggestionCard("sg-scroll", in: app)
        XCTAssertTrue(any(app, "chat-topic-suggestion-title").label.contains("Terminal scrollback"))
        XCTAssertTrue(any(app, "chat-topic-suggestion-count").label.contains("12 earlier messages come along"),
                      "the agent picked the messages; the card says how many")
        XCTAssertFalse(app.buttons["Choose messages"].exists, "no message selection")
        XCTAssertTrue(any(app, "chat-topic-suggestion-mark-sg-scroll").exists(within: 5),
                      "a line marks where the subject began")
        shot(app, "topic-suggestion-open")

        card.buttons["chat-topic-suggestion-start"].tap()
        let title = app.staticTexts["topic-chat-title"].firstMatch
        XCTAssertTrue(poll(10, every: 0.3) { title.exists && title.label == "Terminal scrollback" },
                      "Start opens the new topic")
        shot(app, "topic-suggestion-started")

        showInbox(app)
        let note = any(app, "chat-topic-continued-sg-scroll")
        XCTAssertTrue(note.exists(within: 10), "the Inbox keeps one line for it")
        XCTAssertTrue(note.label.contains("Continued in topic"), note.label)
        XCTAssertTrue(note.label.contains("Terminal scrollback"), note.label)
        XCTAssertFalse(any(app, "chat-topic-suggestion-sg-scroll").exists, "the card is gone")
        XCTAssertFalse(any(app, "chat-topic-suggestion-mark-sg-scroll").exists, "and its marker")
        shot(app, "topic-suggestion-continued")

        note.tap()
        XCTAssertTrue(poll(10, every: 0.3) { title.exists && title.label == "Terminal scrollback" },
                      "the line opens the topic")
    }

    /// Not now: the card becomes one faint line and nothing else changes.
    func testNotNowLeavesADismissedLine() {
        let app = launch("chatview")
        openHerdrApp(app)
        let card = suggestionCard("sg-scroll", in: app)
        card.buttons["chat-topic-suggestion-dismiss"].tap()
        let line = any(app, "chat-topic-suggestion-dismissed-sg-scroll")
        XCTAssertTrue(line.exists(within: 10), "a dismissed suggestion is one quiet line")
        XCTAssertTrue(line.label.contains("Terminal scrollback"), line.label)
        XCTAssertFalse(any(app, "chat-topic-suggestion-sg-scroll").exists, "no card any more")
        XCTAssertFalse(any(app, "chat-topic-suggestion-mark-sg-scroll").exists)
        XCTAssertFalse(app.staticTexts["topic-chat-title"].exists, "no topic opened")
        shot(app, "topic-suggestion-dismissed")
    }

    /// The fork lists an open suggestion (and sends `agent.topics.changed`) at once, but its
    /// transcript entry lands only after the Inbox's turn ends: the card shows from the list.
    func testSuggestionShowsFromTheListBeforeTheTranscriptHasIt() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SUGGEST_LIST_ONLY": "1"])
        openHerdrApp(app)
        let card = suggestionCard("sg-scroll", in: app)
        XCTAssertTrue(any(app, "chat-topic-suggestion-count").label.contains("12 earlier messages come along"))
        XCTAssertTrue(any(app, "chat-topic-suggestion-mark-sg-scroll").exists(within: 5), "the marker comes from the list too")
        card.buttons["chat-topic-suggestion-start"].tap()
        let title = app.staticTexts["topic-chat-title"].firstMatch
        XCTAssertTrue(poll(10, every: 0.3) { title.exists && title.label == "Terminal scrollback" })
        let status = app.descendants(matching: .any)["topic-status-t-sug-1"].firstMatch
        XCTAssertTrue(status.exists(within: 5), "the new topic shows its status")
        XCTAssertTrue(status.label.contains("Starting"), "a seeding topic is starting: \(status.label)")

        // Back in the Inbox the transcript still has no entry: the line is the app's own.
        showInbox(app)
        let note = any(app, "chat-topic-continued-sg-scroll")
        XCTAssertTrue(note.exists(within: 10), "Continued in topic shows at once, before the transcript has it")
        XCTAssertTrue(note.label.contains("Terminal scrollback"), note.label)
        XCTAssertFalse(any(app, "chat-topic-suggestion-sg-scroll").exists, "no card any more")
    }

    /// Not now on a suggestion only the list has: the compact line shows at once.
    func testNotNowOnAListOnlySuggestionShowsTheLineAtOnce() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SUGGEST_LIST_ONLY": "1"])
        openHerdrApp(app)
        suggestionCard("sg-scroll", in: app).buttons["chat-topic-suggestion-dismiss"].tap()
        let line = any(app, "chat-topic-suggestion-dismissed-sg-scroll")
        XCTAssertTrue(line.exists(within: 10), "the Not now line shows before the transcript entry arrives")
        XCTAssertTrue(line.label.contains("Terminal scrollback"), line.label)
        XCTAssertFalse(any(app, "chat-topic-suggestion-sg-scroll").exists)
        XCTAssertFalse(any(app, "chat-topic-suggestion-mark-sg-scroll").exists)
    }

    /// omp makes an accept final only once the topic has started; a start that fails puts the
    /// suggestion back to open. The reader stays on the Inbox chat (there is no topic to open),
    /// and the local "Continued in topic" line yields to the list: the mounted chat redraws the
    /// card with Start and Not now (herdrup#790).
    func testASuggestionTheServerReopensComesBackAfterStart() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SUGGEST_LIST_ONLY": "1",
                                      "HERDR_MOCK_TOPICS_ACCEPT_REVERTS": "1",
                                      "HERDR_MOCK_TOPICS_POLL_SECONDS": "2"])
        openHerdrApp(app)
        suggestionCard("sg-scroll", in: app).buttons["chat-topic-suggestion-start"].tap()
        let card = any(app, "chat-topic-suggestion-sg-scroll")
        XCTAssertTrue(poll(15, every: 0.3) {
            card.exists && card.buttons["chat-topic-suggestion-start"].exists
                && !any(app, "chat-topic-continued-sg-scroll").exists
        }, "the server lists it open again: the card is back on the chat that stayed open")
        XCTAssertTrue(card.buttons["chat-topic-suggestion-dismiss"].exists, "with Not now")
        XCTAssertFalse(app.staticTexts["topic-chat-title"].exists, "no topic opened")
        XCTAssertFalse(any(app, "topics-view").exists, "the reader never left the Inbox chat")
        shot(app, "topic-suggestion-reopened")
    }

    /// herdrup#970: after Not now the server first answers its kept, stale list, which still has
    /// the suggestion open. The line stays; the old card does not come back.
    func testAStaleListDoesNotBringASettledSuggestionBack() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SUGGEST_LIST_ONLY": "1",
                                      "HERDR_MOCK_TOPICS_STALE_AFTER_SETTLE": "1",
                                      "HERDR_MOCK_TOPICS_POLL_SECONDS": "2"])
        openHerdrApp(app)
        suggestionCard("sg-scroll", in: app).buttons["chat-topic-suggestion-dismiss"].tap()
        let line = any(app, "chat-topic-suggestion-dismissed-sg-scroll")
        XCTAssertTrue(line.exists(within: 10))
        let card = any(app, "chat-topic-suggestion-sg-scroll")
        XCTAssertFalse(poll(7, every: 0.3) { card.exists }, "three stale lists later the card is still gone")
        XCTAssertTrue(line.exists, "the Not now line stays")
    }

    /// The same in the topics list: Not now clears the proposals although the list is stale.
    func testAStaleListDoesNotKeepSettledProposals() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_STALE_AFTER_SETTLE": "1",
                                      "HERDR_MOCK_TOPICS_POLL_SECONDS": "2"])
        openHerdrApp(app)
        let segment = app.buttons["chat-switch-topics"]
        XCTAssertTrue(segment.exists(within: 12))
        segment.tap()
        let proposal = app.buttons["topics-proposal-sg-scroll"]
        XCTAssertTrue(proposal.exists(within: 10))
        app.buttons["topics-proposals-dismiss"].tap()
        XCTAssertTrue(proposal.waitForNonExistence(timeout: 6), "Not now clears the proposal")
        XCTAssertFalse(poll(5, every: 0.3) { proposal.exists }, "and later stale lists keep it away")
    }

    /// herdrup#1590: Not now in the Inbox chat settles the suggestion in the topics list too,
    /// while every list is still herdr's stale one.
    func testNotNowInTheInboxSettlesTheTopicsListToo() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_STALE_AFTER_SETTLE": "1",
                                      "HERDR_MOCK_TOPICS_POLL_SECONDS": "2"])
        openHerdrApp(app)
        suggestionCard("sg-scroll", in: app).buttons["chat-topic-suggestion-dismiss"].tap()
        XCTAssertTrue(any(app, "chat-topic-suggestion-dismissed-sg-scroll").exists(within: 8), "Not now went through")
        app.buttons["chat-switch-topics"].tap()
        XCTAssertTrue(any(app, "topic-row-t-diokan").exists(within: 10), "the topics list is open")
        let proposal = app.buttons["topics-proposal-sg-scroll"]
        XCTAssertFalse(poll(7, every: 0.3) { proposal.exists }, "the settled suggestion is not proposed again")
        shot(app, "topic-suggestion-settled-in-both")
    }

    /// herdrup#1591: Topics opened while the Inbox chat's list call is still on its way asks for
    /// the list itself, instead of waiting for the next poll a minute later.
    func testTopicsOpenedDuringAListCallStillRefreshes() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SLOW_SECOND_LIST": "10",
                                      "HERDR_MOCK_TOPICS_POLL_SECONDS": "60"])
        openHerdrApp(app)
        let segment = app.buttons["chat-switch-topics"]
        XCTAssertTrue(segment.exists(within: 12))
        segment.tap()
        XCTAssertTrue(any(app, "topics-view").exists(within: 5))
        XCTAssertTrue(app.buttons["topics-proposal-sg-scroll"].exists(within: 30),
                      "the list Topics asked for shows the new suggestion")
    }

    /// herdrup#790: a suggestion that arrives only through the topics list, while the Inbox chat
    /// stays open, draws its card without the reader leaving or touching the chat.
    func testAListOnlySuggestionAppearsOnAnOpenInboxChat() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SUGGEST_LIST_ONLY": "1",
                                      "HERDR_MOCK_TOPICS_SUGGEST_AFTER": "8",
                                      "HERDR_MOCK_TOPICS_POLL_SECONDS": "2"])
        openHerdrApp(app)
        XCTAssertTrue(app.descendants(matching: .any)["chat-reply"].firstMatch.exists(within: 12),
                      "the Inbox chat is open")
        let card = any(app, "chat-topic-suggestion-sg-scroll")
        XCTAssertFalse(card.exists, "no suggestion yet")
        XCTAssertTrue(card.exists(within: 25), "the list's new suggestion is drawn on the open chat")
        XCTAssertTrue(any(app, "chat-topic-suggestion-count").label.contains("12 earlier messages come along"))
        XCTAssertFalse(any(app, "topics-view").exists, "the reader never left the Inbox chat")
        shot(app, "topic-suggestion-arrives-on-open-chat")
    }

    // MARK: herdr#494

    /// `seed_too_large`: the earlier messages are too big to copy into a new topic. No topic
    /// starts; the card says so plainly and keeps Start, so it can be tried again.
    func testSeedTooLargeKeepsTheCardWithStart() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SEED_TOO_LARGE": "1"])
        openHerdrApp(app)
        let card = suggestionCard("sg-scroll", in: app)
        card.buttons["chat-topic-suggestion-start"].tap()
        let problem = any(app, "chat-topic-suggestion-problem")
        XCTAssertTrue(problem.exists(within: 10), "the card says why")
        XCTAssertTrue(problem.label.contains("too long to copy into a new topic"), problem.label)
        let start = card.buttons["chat-topic-suggestion-start"]
        XCTAssertTrue(poll(5, every: 0.3) { start.exists && start.isEnabled }, "Start stays, for another try")
        XCTAssertFalse(app.staticTexts["topic-chat-title"].exists, "no topic opened")
        XCTAssertFalse(any(app, "chat-topic-continued-sg-scroll").exists, "no Continued line")
        shot(app, "topic-suggestion-seed-too-large")
    }

    /// `start_failed`: Start opened the new topic, then it ended before its first turn. The
    /// reader is taken back to the Inbox, where the suggestion shows open again.
    func testStartFailedReturnsToTheInboxWithTheSuggestionOpen() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_START_FAILS": "4"])
        openHerdrApp(app)
        suggestionCard("sg-scroll", in: app).buttons["chat-topic-suggestion-start"].tap()
        let title = app.staticTexts["topic-chat-title"].firstMatch
        XCTAssertTrue(poll(10, every: 0.3) { title.exists && title.label == "Terminal scrollback" },
                      "Start opens the new topic")
        let card = any(app, "chat-topic-suggestion-sg-scroll")
        XCTAssertTrue(poll(20, every: 0.3) {
            card.exists && card.buttons["chat-topic-suggestion-start"].exists
        }, "start_failed: back on the Inbox, the suggestion open again")
        XCTAssertTrue(app.buttons["chat-switch-chat"].isSelected, "on the Inbox chat")
        XCTAssertFalse(any(app, "chat-topic-continued-sg-scroll").exists, "no stale Continued line")
        shot(app, "topic-suggestion-start-failed")
    }

    // MARK: Organise

    /// Organise in the Topics bar: the proposals appear in the list, ticked, above the topics.
    /// Untick one, Create 2 topics: the two become topics, and the list has no proposals left.
    func testOrganiseProposesTickedTopicsAndCreatesThem() {
        let app = launch("chatview")
        openHerdrApp(app)
        // The Inbox's own open suggestion is set aside first, so the list holds Organise's only.
        suggestionCard("sg-scroll", in: app).buttons["chat-topic-suggestion-dismiss"].tap()
        XCTAssertTrue(any(app, "chat-topic-suggestion-dismissed-sg-scroll").exists(within: 10))

        let segment = app.buttons["chat-switch-topics"]
        XCTAssertTrue(segment.exists(within: 12))
        segment.tap()
        let organise = app.buttons["topics-organise"]
        XCTAssertTrue(organise.exists(within: 10), "Organise is an icon in the Topics bar's capsule")
        organise.tap()

        let servers = app.buttons["topics-proposal-sg-org-servers"]
        let ci = app.buttons["topics-proposal-sg-org-ci"]
        let checks = app.buttons["topics-proposal-sg-org-checks"]
        XCTAssertTrue(servers.exists(within: 15), "the proposals appear in the list")
        XCTAssertTrue(ci.exists && checks.exists)
        for proposal in [servers, ci, checks] {
            XCTAssertTrue((proposal.value as? String ?? "").hasPrefix("Ticked"), "ticked: \(String(describing: proposal.value))")
        }
        XCTAssertLessThan(servers.frame.minY, app.buttons["topic-row-t-diokan"].frame.minY, "above the topics")
        let create = app.buttons["topics-proposals-create"]
        XCTAssertEqual(create.label, "Create 3 topics")
        XCTAssertTrue(app.buttons["topics-proposals-dismiss"].exists, "with Not now")
        shot(app, "topics-organise-proposals")

        checks.tap()
        XCTAssertTrue(poll(5, every: 0.2) { (checks.value as? String ?? "").hasPrefix("Not ticked") })
        XCTAssertEqual(create.label, "Create 2 topics")
        create.tap()

        XCTAssertTrue(servers.waitForNonExistence(timeout: 10), "the proposals are settled")
        XCTAssertFalse(checks.exists, "the unticked one is dismissed")
        XCTAssertFalse(app.buttons["topics-proposals-create"].exists)
        let created = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "topic-row-t-sug-"))
        XCTAssertTrue(poll(10, every: 0.3) { created.count == 2 }, "two topics were created, got \(created.count)")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Server updates")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "Fork CI")).firstMatch.exists)
        shot(app, "topics-organise-created")
    }

    // MARK: Guest

    /// A guest sees the suggestion and may act on it, but has no Topics switch.
    func testGuestSeesTheSuggestionButNotTheSwitch() {
        let app = launch("guestchat")
        XCTAssertTrue(app.buttons["guest-tab-chat"].exists(within: 12))
        let card = suggestionCard("sg-bench", in: app)
        XCTAssertTrue(card.buttons["chat-topic-suggestion-start"].exists, "guests may start it")
        XCTAssertTrue(card.buttons["chat-topic-suggestion-dismiss"].exists, "and set it aside")
        XCTAssertTrue(any(app, "chat-topic-suggestion-count").label.contains("12 earlier messages come along"))
        XCTAssertFalse(app.buttons["Turn on topics"].exists, "the switch is the owner's")
        XCTAssertFalse(app.buttons["Turn off topics"].exists)
        shot(app, "topic-suggestion-guest")

        card.buttons["chat-topic-suggestion-start"].tap()
        let title = app.staticTexts["topic-chat-title"].firstMatch
        XCTAssertTrue(poll(10, every: 0.3) { title.exists && title.label == "TensorFold bench" },
                      "a guest's Start opens the topic too")
        XCTAssertFalse(app.buttons["Turn on topics"].exists)
    }
}
