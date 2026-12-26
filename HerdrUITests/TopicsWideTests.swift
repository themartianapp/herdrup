import UIKit
import XCTest

/// The Topics tests whose layout or steps differ on iPad: the full tier runs this class there
/// too (`ipad` in .macserve.json).
final class TopicsWideTests: TopicsTestCase {

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// Topics drew its column beside the conversation: only on iPad, and only where the pane
    /// fits both (`topicsSizeClass`: the 320 pt column and 280 pt of conversation). Narrower
    /// (a smaller iPad, a wide Agents sidebar) it lays out as on iPhone, a panel over the Inbox
    /// (post-merge review of #1139). Ask with the topics list showing and no topic open.
    private func topicsColumnShown(_ app: XCUIApplication) -> Bool {
        isPad && !app.descendants(matching: .any)["topics-panel-scrim"].firstMatch.exists
    }

    /// The narrowest pane that fits the topics column beside a conversation (`topicsSizeClass`).
    private static let columnFitWidth: CGFloat = 320 + 1 + 280

    // MARK: Owner

    /// Topics lists the Inbox first, then the open topics by last activity, then the closed
    /// one; each row has its status. A topic opens its own chat, whose composer sends to that
    /// topic only, and the Inbox opens the agent's own Chat.
    func testTopicsListOpensATopicAndSendsToIt() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        XCTAssertTrue(app.buttons["chat-switch-topics"].isSelected)
        XCTAssertTrue(app.buttons["topics-inbox-row"].exists(within: 8), "the Inbox is pinned first")
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8), "the topics should load")
        let column = topicsColumnShown(app)
        XCTAssertTrue(row("t-board", in: app).exists)
        XCTAssertTrue(row("t-nippon", in: app).exists, "a closed topic is still listed")
        XCTAssertEqual(diokan.label, "Diokan term sheet", "the row is named by its title")
        XCTAssertTrue((diokan.value as? String ?? "").hasPrefix("Working"),
                      "a running topic says so: \(String(describing: diokan.value))")
        XCTAssertTrue((row("t-nippon", in: app).value as? String ?? "").hasPrefix("Closed"))
        XCTAssertLessThan(app.buttons["topics-inbox-row"].frame.minY, diokan.frame.minY, "the Inbox comes first")
        XCTAssertLessThan(diokan.frame.minY, row("t-board", in: app).frame.minY, "newest activity first")
        XCTAssertLessThan(row("t-board", in: app).frame.minY, row("t-nippon", in: app).frame.minY,
                          "closed topics come last")
        attach(app, "topics-list")

        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app), "a topic opens its chat")
        XCTAssertTrue(app.staticTexts["Draft the term sheet comparison for Diokan."]
            .firstMatch.exists(within: 10), "the topic's own conversation (agent.transcript with topic)")
        // The Inbox row's preview still names the Inbox's question beside the column (the list
        // stays); the Inbox's own chat would draw it as a question card.
        XCTAssertFalse(app.descendants(matching: .any)["chat-ask"].exists, "not the Inbox's conversation")
        if column {
            XCTAssertTrue(diokan.exists, "beside the column the topics list stays")
        }
        attach(app, "topics-chat")

        let field = app.textViews["topic-composer-input"]
        XCTAssertTrue(field.exists(within: 8))
        field.tap()
        // The Topics view is drawn over the page's (hidden) composer with a negative bottom
        // padding: its own composer must still clear the keyboard, once, not twice.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists(within: 5), "focusing the topic composer brings up the keyboard")
        let window = app.windows.firstMatch.frame
        // The message is built only on failure: frames plus the element tree name what covers
        // the composer's hit point.
        XCTAssertTrue(field.waitForHittable(timeout: 5),
                      "the composer stays reachable over the keyboard: field \(field.frame) keyboard \(keyboard.frame) window \(window)\n\(app.debugDescription)")
        _ = poll(3, every: 0.3) { field.frame.maxY <= keyboard.frame.minY + 1 }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "topics-composer-keyboard"
        shot.lifetime = .keepAlways
        add(shot)
        if isPad {
            XCTAssertLessThanOrEqual(field.frame.maxY, window.maxY,
                                     "the composer is on screen: \(field.frame) in \(window)")
            XCTAssertGreaterThanOrEqual(field.frame.minY, window.minY,
                                        "the composer is not shifted off the top: \(field.frame) in \(window)")
        } else {
            XCTAssertLessThanOrEqual(field.frame.maxY, keyboard.frame.minY + 1,
                                     "the composer sits above the keyboard: \(field.frame) vs \(keyboard.frame)")
        }
        field.typeText("Add the second lender")
        app.buttons["topic-send-button"].tap()
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Add the second lender"))
        XCTAssertTrue(sent.firstMatch.exists(within: 10), "the topic's chat shows the message sent to it")

        if !column {
            app.buttons["topic-back"].tap()
            XCTAssertTrue(app.buttons["topics-inbox-row"].exists(within: 6), "back to the list")
        }
        app.buttons["topics-inbox-row"].tap()
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 8), "the Inbox is the agent's own Chat")
        if column {
            // Owner, 2026-12-06: the Inbox opens beside the topics column, like a topic.
            XCTAssertTrue(app.buttons["chat-switch-topics"].isSelected, "the topics column stays")
            XCTAssertTrue(poll(5, every: 0.3) { app.buttons["topics-inbox-row"].isSelected },
                          "the Inbox is the open conversation")
            XCTAssertTrue(diokan.exists, "beside the topics")
        } else {
            XCTAssertTrue(app.buttons["chat-switch-chat"].isSelected)
        }
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask"].exists(within: 8),
                      "the agent's own conversation, with its question")
    }

    // MARK: iPad layout (post-merge review of #1126)

    /// Choosing a topic from a filtered list swaps only the conversation beside the column: the
    /// list keeps its search, so the next result is one tap away.
    func testChoosingATopicKeepsTheColumnsSearch() throws {
        guard isPad else { throw XCTSkip("the topics column is iPad's") }
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        guard topicsColumnShown(app) else { throw XCTSkip("this iPad's pane is too narrow for the topics column") }
        let search = app.textFields["topics-search-field"].firstMatch
        XCTAssertTrue(search.waitForHittable(timeout: 8), "the column's search")
        search.tap()
        search.typeText("Diokan")
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.waitForHittable(timeout: 8), "the match is listed")
        XCTAssertTrue(row("t-board", in: app).waitForNonExistence(timeout: 5), "the list is filtered")
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        XCTAssertEqual(search.value as? String, "Diokan", "the search stays as typed")
        XCTAssertFalse(row("t-board", in: app).exists, "the list stays filtered")
    }

    /// Find searches the open conversation: with the Inbox's Find open, choosing a topic from the
    /// list closes it rather than leaving its field up with no toggle to close it.
    func testChoosingATopicClosesTheInboxFind() throws {
        guard isPad else { throw XCTSkip("the Inbox beside the topics column is iPad's") }
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        guard topicsColumnShown(app) else { throw XCTSkip("this iPad's pane is too narrow for the topics column") }
        let toggle = app.buttons["terminal-find"].firstMatch
        XCTAssertTrue(toggle.waitForHittable(timeout: 8), "the Inbox beside the column has Find")
        toggle.tap()
        let field = app.textFields["terminal-find-field"].firstMatch
        XCTAssertTrue(field.exists(within: 5))
        field.typeText("check")
        row("t-diokan", in: app).tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "the Inbox's search closed with the topic open")
        app.buttons["topics-inbox-row"].firstMatch.tap()
        XCTAssertTrue(toggle.waitForHittable(timeout: 8), "back on the Inbox, Find is there to open again")
        XCTAssertFalse(field.exists, "and closed")
    }

    /// The Agents sidebar stands beside the pane, with its resize handle, only in a landscape
    /// window at least 1000 pt wide; a portrait one floats it over the pane (iPadOS's rule).
    private func standTheSidebarBesideThePane() {
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
    }

    /// A pane too narrow for the column and a readable Inbox beside it lays Topics out as on
    /// iPhone: a panel over the Inbox, not a sliver beside it. The sidebar floats over a narrow
    /// window's pane, so on iPad this is a small window (`HERDR_MOCK_WINDOW_WIDTH`), one point
    /// too narrow for both.
    func testANarrowPaneLaysTopicsOutAsAPanel() throws {
        guard isPad else { throw XCTSkip("the size class is regular only on iPad") }
        let app = launch("chatview", ["HERDR_MOCK_WINDOW_WIDTH": "\(Int(Self.columnFitWidth) - 1)"])
        openHerdrApp(app)
        _ = openTopics(app)
        XCTAssertTrue(app.descendants(matching: .any)["topics-panel-scrim"].firstMatch.exists(within: 8),
                      "the topics panel lies over the Inbox")
        XCTAssertTrue(app.buttons["topics-inbox-row"].exists(within: 8), "with its list")
    }

    /// Widening the Agents sidebar past the column's fit lays an open topic out as on iPhone
    /// without remounting its conversation: the composer keeps the keyboard and what was typed,
    /// and a transcript scrolled back to its opening message still shows it (post-merge reviews
    /// of #1139 and #1143: a width change reflows the rows, and must not move the reader).
    /// Where the widest sidebar still leaves room for the column (the 13-inch iPad in
    /// landscape), the column stays and the same conversation must survive the reflow.
    func testResizingTheSidebarKeepsTheOpenTopicsConversation() throws {
        guard isPad else { throw XCTSkip("the Agents sidebar and the topics column are iPad's") }
        standTheSidebarBesideThePane()
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_LONG": "1"])
        // The drag below is saved (`ui.sidebarWidth`) and the `chatview` mock keeps it across
        // launches: start from the default and leave it there, so a retry or a later test
        // never starts with this test's wider sidebar.
        let handle = app.descendants(matching: .any)["sidebar-resize-handle"].firstMatch
        XCTAssertTrue(handle.exists(within: 10), "the Agents sidebar's resize handle")
        handle.doubleTap()
        addTeardownBlock {
            if app.state == .runningForeground, handle.exists { handle.doubleTap() }
        }
        openHerdrApp(app)
        _ = openTopics(app)
        row("t-diokan", in: app).tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        guard !app.buttons["topic-back"].exists else {
            throw XCTSkip("this iPad's pane is too narrow for the topics column even at the default sidebar")
        }
        let input = app.textViews["topic-composer-input"].firstMatch
        XCTAssertTrue(input.waitForHittable(timeout: 8), "the topic's composer")
        // The opening message, between the topic's header and its composer, hittable.
        let title = app.staticTexts["topic-chat-title"].firstMatch
        let opening = app.staticTexts["Draft the term sheet comparison for Diokan."].firstMatch
        let openingInView = {
            opening.exists && opening.frame.minY >= title.frame.maxY
                && opening.frame.maxY <= input.frame.minY && opening.isHittableOnScreen
        }
        let latest = app.staticTexts["Clause 24 holds on the base case."].firstMatch
        XCTAssertTrue(latest.waitForHittable(timeout: 10),
                      "precondition: the topic opens on its newest reply")
        XCTAssertFalse(openingInView(), "precondition: the opening message is out of view")
        // Scroll back to the opening message (the oldest: swiping stops once it shows).
        let transcript = app.descendants(matching: .any)["topic-chat"].firstMatch
            .descendants(matching: .any)["chat-view"].firstMatch
        for _ in 0..<12 where !openingInView() { transcript.swipeDown() }
        XCTAssertTrue(poll(3, every: 0.2) { openingInView() }, "precondition: scrolled back to the opening message")
        input.tap()
        input.typeText("keep me")
        XCTAssertTrue(poll(5, every: 0.2) { input.value(forKey: "hasKeyboardFocus") as? Bool == true },
                      "precondition: the composer has the keyboard")
        XCTAssertTrue(openingInView(), "precondition: the keyboard leaves the opening message in view")
        attach(app, "topics-resize-scrolled-before")
        XCTAssertTrue(handle.exists, "the Agents sidebar's resize handle")
        // Widen the sidebar as far as it goes: whether that crosses the column's fit depends on
        // the window (post-merge review of #1143), so the pane it leaves decides what to expect.
        let startX = handle.frame.midX
        let grip = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.2, thenDragTo: grip.withOffset(CGVector(dx: 200, dy: 0)))
        _ = poll(3, every: 0.2) { handle.frame.midX > startX + 1 }
        let pane = app.windows.firstMatch.frame.maxX - handle.frame.midX
        if pane < Self.columnFitWidth - 1 {
            XCTAssertTrue(app.buttons["topic-back"].exists(within: 8),
                          "a pane too narrow for the column (\(Int(pane)) pt) shows the topic as on iPhone")
        } else {
            XCTAssertFalse(app.buttons["topic-back"].exists,
                           "a pane with room for the column (\(Int(pane)) pt) keeps it beside the topic")
        }
        XCTAssertTrue(poll(5, every: 0.2) { input.value(forKey: "hasKeyboardFocus") as? Bool == true },
                      "the same conversation: its composer still has the keyboard")
        XCTAssertEqual(input.value as? String, "keep me", "and what was typed")
        XCTAssertTrue(poll(3, every: 0.2) { openingInView() },
                      "the transcript keeps its place: the opening message is still in view")
        XCTAssertFalse(latest.isHittableOnScreen, "not thrown back to the newest reply")
        attach(app, "topics-resize-scrolled-after")
    }

    /// New topic: a title and the first message start it, and it opens.
    func testNewTopicStartsAndOpens() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let new = app.buttons["topics-new"]
        XCTAssertTrue(new.exists(within: 8))
        let column = topicsColumnShown(app)
        new.tap()
        let title = app.textFields["topics-new-title"]
        XCTAssertTrue(title.exists(within: 6), "New topic asks for a title")
        let start = app.buttons["topics-new-start"]
        XCTAssertFalse(start.isEnabled, "nothing to start yet")
        title.tap()
        title.typeText("Solar plan")
        let message = app.descendants(matching: .any)["topics-new-message"].firstMatch
        message.tap()
        message.typeText("Compare the two arsenic remediation quotes.")
        XCTAssertTrue(start.isEnabled)
        attach(app, "topics-new")
        start.tap()

        XCTAssertTrue(topicChatOpen("Solar plan", in: app), "the new topic opens")
        XCTAssertTrue(app.staticTexts["Compare the two arsenic remediation quotes."].firstMatch.exists(within: 10),
                      "its first message is its conversation's first turn")
        if !column { app.buttons["topic-back"].tap() }
        XCTAssertTrue(row("t-new-1", in: app).exists(within: 8), "the list has the new topic")
    }

    // MARK: A topic behaves like the Inbox chat (2026-11-25)

    /// A working topic shows the Inbox's working dots in its chat, and the model line under
    /// it from the topic's page; an idle one shows no dots.
    func testATopicShowsTheWorkingDotsAndTheModel() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        let column = topicsColumnShown(app)
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        let dots = app.descendants(matching: .any)["chat-working"].firstMatch
        XCTAssertTrue(dots.exists(within: 10), "a running topic shows the working dots, as the Inbox does")
        let model = app.descendants(matching: .any)["chat-model"].firstMatch
        XCTAssertTrue(model.exists(within: 10), "the topic's model line shows")
        XCTAssertTrue(model.label.contains("mock-topic-model"), model.label)
        attach(app, "topics-working-dots")

        if !column {
            app.buttons["topic-back"].tap()
        }
        let board = row("t-board", in: app)
        XCTAssertTrue(board.exists(within: 8))
        board.tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app))
        XCTAssertTrue(app.staticTexts["Liquidity page drafted; waiting on the November actuals."]
            .firstMatch.exists(within: 10))
        XCTAssertFalse(dots.exists, "an idle topic shows no dots")
    }

    /// iPhone: a topic is full screen, without the page's switch, so its header has Terminal,
    /// which opens the agent's pane; Topics brings the topic back. iPad keeps the switch.
    func testPhoneTopicHeaderOpensTheTerminal() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        let terminal = app.buttons["topic-terminal"]
        if isPad {
            XCTAssertFalse(terminal.exists, "iPad keeps the page's switch beside the topic")
            XCTAssertTrue(app.buttons["chat-switch-terminal"].exists)
            return
        }
        XCTAssertTrue(terminal.exists(within: 5), "the topic's header offers the Terminal")
        XCTAssertTrue(terminal.isHittableOnScreen)
        attach(app, "topics-phone-terminal-button")
        terminal.tap()
        let terminalSegment = app.buttons["chat-switch-terminal"]
        XCTAssertTrue(terminalSegment.exists(within: 8), "the page and its switch are back")
        XCTAssertTrue(poll(8, every: 0.3) { terminalSegment.isSelected }, "on the agent's terminal")
        app.buttons["chat-switch-topics"].tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app), "Topics brings the open topic back")
    }

    /// The Terminal and back: the topic's draft, its text and its file, is still there (#854).
    func testTheTerminalKeepsTheTopicsDraft() {
        let app = launch("chatview", ["HERDR_MOCK_PICKED_FILE": "1"])
        _ = openTopicWithAFile("t-board", "Q4 board pack", in: app)
        let field = app.textViews["topic-composer-input"]
        field.tap()
        field.typeText("Keep me")
        if isPad {
            app.buttons["chat-switch-terminal"].tap()
        } else {
            app.buttons["topic-terminal"].tap()
        }
        let terminalSegment = app.buttons["chat-switch-terminal"]
        XCTAssertTrue(poll(8, every: 0.3) { terminalSegment.exists && terminalSegment.isSelected }, "on the terminal")
        app.buttons["chat-switch-topics"].tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app), "Topics brings the topic back")
        XCTAssertTrue(app.descendants(matching: .any)["topic-attachment"].firstMatch.exists(within: 5),
                      "with its file")
        XCTAssertTrue((app.textViews["topic-composer-input"].value as? String ?? "").contains("Keep me"),
                      "and its text")
        XCTAssertEqual(gramPosts(in: app), 0, "nothing was sent")
    }

    /// A send still running when the reader opens the Terminal and comes back: the remounted
    /// chat shows it running, Send held, until it settles; one Gram and one message, not two.
    func testASendInFlightIsNotSentAgainAfterTheTerminal() {
        // Long enough that the trip to the Terminal and back fits on an overloaded Mac, where
        // 12 s ran out before the chat was back.
        let app = launch("chatview", ["HERDR_MOCK_PICKED_FILE": "1", "HERDR_MOCK_TOPICS_SEND_DELAY": "30"])
        let chip = openTopicWithAFile("t-board", "Q4 board pack", in: app)
        let field = app.textViews["topic-composer-input"]
        field.tap()
        field.typeText("Only once")
        app.buttons["topic-send-button"].tap()
        XCTAssertTrue(poll(10, every: 0.25) { gramPosts(in: app) == 1 }, "the file posts, the message waits")
        if isPad {
            app.buttons["chat-switch-terminal"].tap()
        } else {
            app.buttons["topic-terminal"].tap()
        }
        let terminalSegment = app.buttons["chat-switch-terminal"]
        XCTAssertTrue(poll(8, every: 0.3) { terminalSegment.exists && terminalSegment.isSelected }, "on the terminal")
        app.buttons["chat-switch-topics"].tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app), "Topics brings the topic back")
        let send = app.buttons["topic-send-button"]
        XCTAssertTrue(send.exists(within: 5), "the file is still in the draft while its send runs")
        XCTAssertEqual(probe("topic-send-calls", in: app).label, "none", "the message is still on its way")
        XCTAssertFalse(send.isEnabled, "Send waits for the running send")
        send.tap()
        XCTAssertTrue(poll(45, every: 0.3) { !chip.exists }, "the send settles and the chip clears")
        let sends = probe("topic-send-calls", in: app)
        XCTAssertTrue(poll(5, every: 0.3) { sends.label.contains("Only once") }, "the message reached the topic")
        XCTAssertFalse(sends.label.contains("\n---\n"), "once: \(sends.label)")
        XCTAssertEqual(gramPosts(in: app), 1, "one Gram")
    }

    /// P3: a send's note belongs to its topic. A queued receipt for Diokan that lands after the
    /// reader opened Q4 board pack shows under Diokan, not under Q4 board pack.
    func testALateSendNoteStaysWithItsTopic() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SEND_DELAY": "4"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        let column = topicsColumnShown(app)
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        let field = app.textViews["topic-composer-input"]
        XCTAssertTrue(field.exists(within: 8))
        field.tap()
        field.typeText("Late receipt check")
        app.buttons["topic-send-button"].tap()
        if !column { app.buttons["topic-back"].tap() }
        let board = row("t-board", in: app)
        XCTAssertTrue(board.exists(within: 6))
        board.tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app))
        // The Diokan receipt (queued, after 4 s) lands while Q4 board pack is open.
        let note = app.staticTexts["topic-send-note"].firstMatch
        XCTAssertFalse(note.exists(within: 8), "Diokan's note must not show under Q4 board pack")
        if !column { app.buttons["topic-back"].tap() }
        XCTAssertTrue(diokan.exists(within: 6))
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        XCTAssertTrue(note.exists(within: 6), "the note waits under Diokan")
        XCTAssertTrue(note.label.hasPrefix("Queued"), note.label)
    }
}
