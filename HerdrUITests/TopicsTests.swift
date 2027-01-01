import XCTest

/// An omp agent's Topics (option D, jerryfane/herdr#475), against the `chatview` mock (owner,
/// herdr-app) and the `guestchat` mock (guest, llm-opt) with `HERDR_MOCK_TOPICS` (`TopicsMock`:
/// the pong advertises `agent_topics` and the agent serves three topics, one of them closed).
/// Without it the pong does not advertise topics and the page must look as before.
final class TopicsTests: TopicsTestCase {

    // MARK: Gating

    /// No `agent_topics` in the pong: the page is today's `Chat | Terminal`, with no Topics
    /// segment and no topics call.
    func testNoTopicsWithoutTheCapability() {
        let app = launch("chatview", topics: false)
        openHerdrApp(app)
        XCTAssertTrue(app.buttons["chat-switch-chat"].exists(within: 10), "the Chat switch is there as before")
        XCTAssertTrue(app.buttons["chat-switch-terminal"].exists)
        XCTAssertFalse(app.buttons["chat-switch-topics"].exists, "no capability, no Topics")
        XCTAssertFalse(app.otherElements["topics-view"].exists)
    }

    /// A guest of a host without `agent_topics` gets no Topics tab.
    func testGuestHasNoTopicsTabWithoutTheCapability() {
        let app = launch("guestchat", topics: false)
        XCTAssertTrue(app.buttons["guest-tab-chat"].exists(within: 12))
        XCTAssertFalse(app.buttons["guest-tab-topics"].exists, "no capability, no Topics tab")
    }

    /// About topics, the last icon in the Topics bar's capsule (owner, 2026-12-06), opens "About
    /// topics" (a sheet on iPhone, a popover on iPad); Done closes it.
    func testAboutTopicsOpensAndCloses() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let about = app.buttons["topics.about"]
        XCTAssertTrue(about.exists(within: 8), "the heading has About topics")
        XCTAssertLessThan(about.frame.midY, app.textFields["topics-search-field"].frame.minY,
                          "About sits in the bar, above the search field")
        XCTAssertEqual(about.label, "About topics")
        // A capsule slot (`sectionBarSlot`: 32 or 40 pt wide, the bar's row tall): a tap near
        // its corner, still inside the slot, opens it. The 0.5 pt allows for a fractional origin.
        XCTAssertGreaterThanOrEqual(about.frame.width, 31.5, "a capsule slot, not a bare glyph")
        XCTAssertGreaterThanOrEqual(about.frame.height, 31.5, "a capsule slot, not a bare glyph")
        about.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: about.frame.width / 2 - 4, dy: about.frame.height / 2 - 4)).tap()
        let title = app.staticTexts["About topics"].firstMatch
        XCTAssertTrue(title.exists(within: 6), "About topics opens")
        XCTAssertTrue(app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Nothing is deleted.")).firstMatch.exists,
            "the whole explanation is there")
        attach(app, "topics-about")
        app.buttons["topics-about-done"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 6), "Done closes it")
        XCTAssertTrue(app.otherElements["topics-view"].firstMatch.exists, "back on the list")
    }

    /// The ⋯ of an open topic: its entries, and Close and Reopen. The menu is built anew at each
    /// opening, so the second one offers what the first one changed.
    func testCloseAndReopenFromTheOpenTopicsMenu() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let board = row("t-board", in: app)
        XCTAssertTrue(board.exists(within: 8))
        board.tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app))

        let actions = app.buttons["topic-actions"].firstMatch
        XCTAssertTrue(actions.exists(within: 6), "an open topic has its ⋯")
        XCTAssertEqual(actions.label, "Topic actions")
        XCTAssertGreaterThanOrEqual(actions.frame.width, 43.5, "a full touch target")
        XCTAssertGreaterThanOrEqual(actions.frame.height, 43.5, "a full touch target")
        attach(app, "topic-actions-button")
        actions.tap()
        XCTAssertTrue(app.buttons["chat-toggle-details"].firstMatch.exists(within: 6))
        XCTAssertTrue(app.buttons["chat-toggle-fold-agent-messages"].firstMatch.exists(within: 4))
        attach(app, "topic-actions-open")
        app.buttons["Close"].firstMatch.tap()

        XCTAssertTrue(actions.exists(within: 6))
        let reopen = app.buttons["Reopen"].firstMatch
        XCTAssertTrue(poll(20, every: 1) {
            if reopen.exists { return true }
            if app.buttons["chat-toggle-details"].firstMatch.exists { return false }
            actions.tap()
            return reopen.exists(within: 2)
        }, "a closed topic offers Reopen")
        reopen.tap()
        XCTAssertTrue(reopen.gone(within: 6), "the menu closes")
    }

    /// Close and Reopen from a row's menu; Rename from it too.
    func testCloseReopenAndRenameFromTheRowMenu() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let board = row("t-board", in: app)
        XCTAssertTrue(board.exists(within: 8))

        board.press(forDuration: 1.0)
        let close = app.buttons["Close"]
        XCTAssertTrue(close.exists(within: 6), "the row's menu should offer Close")
        close.tap()
        XCTAssertTrue(poll(15, every: 0.3) { (board.value as? String ?? "").hasPrefix("Closed") },
                      "the topic closes: \(String(describing: board.value))")

        board.press(forDuration: 1.0)
        let reopen = app.buttons["Reopen"]
        XCTAssertTrue(reopen.exists(within: 6), "a closed topic offers Reopen")
        reopen.tap()
        XCTAssertTrue(poll(15, every: 0.3) { (board.value as? String ?? "").hasPrefix("Idle") },
                      "the topic reopens: \(String(describing: board.value))")

        board.press(forDuration: 1.0)
        let rename = app.buttons["Rename…"]
        XCTAssertTrue(rename.exists(within: 6))
        rename.tap()
        let field = app.alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(field.exists(within: 6))
        field.clearAndType("Board pack Q4")
        XCTAssertEqual(field.value as? String, "Board pack Q4", "the field holds only the new title")
        app.alerts.buttons["Rename"].tap()
        XCTAssertTrue(poll(8, every: 0.3) { board.label == "Board pack Q4" }, "renamed: \(board.label)")
    }

    /// `topics_unreachable` keeps the last list on screen, and with topics listed no problem
    /// line shows over them (owner, 2026-11-25: the red-dot line over a list that was there).
    func testUnreachableAgentKeepsTheLastList() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_UNREACHABLE": "1"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        app.buttons["terminal-refresh"].tap()
        // Kept: a negative check; the refresh's failed list must have had time to answer.
        Thread.sleep(forTimeInterval: 3)
        XCTAssertFalse(app.descendants(matching: .any)["topics-problem"].exists,
                       "no problem line over a list that is there")
        XCTAssertTrue(diokan.exists, "the last list stays")
        XCTAssertTrue(row("t-board", in: app).exists)
        attach(app, "topics-kept-without-problem")
    }

    // MARK: Guest

    /// A guest sees and uses the shared agent's topics exactly like the owner (owner decision
    /// 2026-11-19): the Topics tab, the list (polled: guests have no event stream), a topic's
    /// chat and its composer.
    func testGuestSeesAndUsesTopics() {
        let app = launch("guestchat")
        let tab = app.buttons["guest-tab-topics"]
        XCTAssertTrue(tab.exists(within: 12), "a guest gets the Topics tab")
        tab.tap()
        XCTAssertTrue(app.otherElements["topics-view"].firstMatch.exists(within: 8))
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8), "the guest sees the topics")
        attach(app, "topics-guest")
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app), "the guest opens the topic's chat")
        let field = app.textViews["topic-composer-input"]
        XCTAssertTrue(field.exists(within: 8))
        field.tap()
        field.typeText("Guest question for Diokan")
        app.buttons["topic-send-button"].tap()
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Guest question for Diokan"))
        XCTAssertTrue(sent.firstMatch.exists(within: 10), "the guest's message reaches the topic")
    }

    /// #971: the shared agent stops while the guest has a topic open. The composer goes off, and
    /// the page says why above the topic, also on iPhone where the topic is its own screen.
    func testGuestSeesWhyAnOpenTopicCannotSend() {
        let app = launch("guestchat", ["HERDR_MOCK_GUEST_STOPS_IN_TOPIC": "1"])
        let tab = app.buttons["guest-tab-topics"]
        XCTAssertTrue(tab.exists(within: 12))
        tab.tap()
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        let pill = app.descendants(matching: .any)["guest-status-pill"].firstMatch
        XCTAssertTrue(poll(15, every: 0.3) { pill.exists && pill.label.uppercased().contains("NOT RUNNING") },
                      "the open topic says the agent isn't running")
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app), "the topic stays open")
        attach(app, "topics-guest-agent-stopped")
    }

    /// herdrup#1544: with Topics over or beside the Inbox, both on screen, the page follows the
    /// agent's topics once, not once for each of them.
    func testTopicsWithTheInboxFollowsTheAgentOnce() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SUGGEST": "1", "HERDR_MOCK_TOPICS_START_FAILS": "1"])
        openHerdrApp(app)
        XCTAssertTrue(app.descendants(matching: .any)["chat-topic-suggestion-sg-scroll"].firstMatch.exists(within: 12),
                      "the Inbox has the agent's suggestions, so it follows them")
        _ = openTopics(app)
        let subscribers = probe("topics-subscribers", in: app)
        XCTAssertTrue(poll(10, every: 0.3) { subscribers.exists && subscribers.label == "1" },
                      "one subscription, got \(subscribers.label)")
        // Kept: a negative check; a second follow has time to subscribe.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(subscribers.label, "1", "still one")
    }

    // MARK: Post-merge review of #745

    /// #758: the agent's first topics lists fail (`topics_unreachable`, as an agent that offers
    /// its topics a moment late); discovery keeps asking and Topics appears, for the owner.
    func testOwnerDiscoveryRetriesAfterAFailedFirstList() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_FAIL_FIRST": "2", "HERDR_MOCK_TOPICS_DISCOVERY_SECONDS": "3"])
        openHerdrApp(app)
        XCTAssertTrue(app.buttons["chat-switch-chat"].exists(within: 12), "the page opens as before")
        XCTAssertTrue(app.buttons["chat-switch-topics"].exists(within: 25),
                      "a later list succeeds and the page offers Topics")
        _ = openTopics(app)
        XCTAssertTrue(row("t-diokan", in: app).exists(within: 8))
    }

    /// #759: Settings says Topics; the guest picks Terminal while discovery is still pending.
    /// When the topics arrive the Topics tab appears, but the guest's pick stands. Without a
    /// pick, the same setting does open Topics.
    func testGuestExplicitTabSurvivesTopicsArriving() {
        let picked = launch("guestchat", ["HERDR_MOCK_TOPICS_FAIL_FIRST": "2", "HERDR_MOCK_TOPICS_DISCOVERY_SECONDS": "3",
                                          "HERDR_MOCK_CHAT_OPENS_IN": "topics"])
        let terminal = picked.buttons["guest-tab-terminal"]
        XCTAssertTrue(terminal.exists(within: 12))
        XCTAssertFalse(picked.buttons["guest-tab-topics"].exists, "discovery is still pending")
        terminal.tap()
        XCTAssertTrue(picked.buttons["guest-tab-topics"].exists(within: 25), "the topics arrive")
        XCTAssertTrue(terminal.isSelected, "the guest's own pick stands")
        XCTAssertFalse(picked.buttons["guest-tab-topics"].isSelected)
        picked.terminate()

        let unpicked = launch("guestchat", ["HERDR_MOCK_TOPICS_FAIL_FIRST": "2", "HERDR_MOCK_TOPICS_DISCOVERY_SECONDS": "3",
                                            "HERDR_MOCK_CHAT_OPENS_IN": "topics"])
        let topics = unpicked.buttons["guest-tab-topics"]
        XCTAssertTrue(topics.exists(within: 25))
        XCTAssertTrue(poll(5, every: 0.3) { topics.isSelected }, "with no pick, Settings' Topics opens Topics")
    }

    /// #760: the agent's own transcript is refused (`transcript_unsupported`), so there is no
    /// Chat, but it has topics: the page still offers Topics | Terminal.
    func testTopicsWithoutInboxChatStillGetAModeSwitch() {
        let refusals = Array(repeating: "transcript_unsupported", count: 80).joined(separator: ",")
        // Opens in Chat (the default), so the page asks for the transcript and learns it is refused.
        let app = launch("chatview", ["HERDR_MOCK_CHAT_STARTUP": refusals])
        openHerdrApp(app)
        let topics = app.buttons["chat-switch-topics"]
        XCTAssertTrue(topics.exists(within: 15), "Topics is offered without the Inbox's Chat")
        XCTAssertTrue(app.buttons["chat-switch-terminal"].exists)
        XCTAssertFalse(app.buttons["chat-switch-chat"].exists, "no Chat segment while the transcript is refused")
        topics.tap()
        XCTAssertTrue(app.otherElements["topics-view"].firstMatch.exists(within: 8))
        XCTAssertTrue(row("t-diokan", in: app).exists(within: 8))
        app.buttons["chat-switch-terminal"].tap()
        XCTAssertTrue(app.otherElements["topics-view"].firstMatch.gone(within: 6), "and back to the terminal")
    }

    // MARK: Post-merge review of #761

    /// #766: a server that lists topics (`agent_topics`) but does not page a topic's
    /// conversation (no `agent_transcript_topic`): opening a topic says so, with no composer.
    func testTopicWithoutTranscriptSupportShowsTheUnavailableState() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_NO_TRANSCRIPT_TOPIC": "1"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8), "the topics still list")
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        XCTAssertTrue(app.staticTexts["topic-chat-unavailable"].exists(within: 10),
                      "the topic says the server can't show its conversation")
        XCTAssertFalse(app.textViews["topic-composer-input"].exists, "no composer that could not show what it sent")
        XCTAssertFalse(app.buttons["topic-send-button"].exists)
        XCTAssertFalse(app.staticTexts["Draft the term sheet comparison for Diokan."].exists,
                       "and no conversation drawn from the Inbox instead")
        attach(app, "topics-transcript-unavailable")
    }

    // MARK: Post-merge review of #768

    /// #775: on a capable server a topic whose session is still starting answers its first
    /// transcript calls with `transcript_unsupported`. That is passing: the chat stays mounted,
    /// keeps polling (1 s, 2 s, …) and shows the conversation once the server answers, without
    /// leaving and reopening the topic, and never shows the permanent unavailable state.
    func testATransientTranscriptRefusalRecoversInPlace() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_TRANSCRIPT_STARTUP": "2"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        XCTAssertFalse(app.staticTexts["topic-chat-unavailable"].exists, "a passing refusal is not the permanent state")
        XCTAssertTrue(app.staticTexts["Draft the term sheet comparison for Diokan."].firstMatch.exists(within: 15),
                      "the conversation appears once the server answers")
        XCTAssertTrue(app.textViews["topic-composer-input"].exists, "and the composer is there")
        XCTAssertFalse(app.staticTexts["topic-chat-unavailable"].exists)
    }

    /// The agent is busy: every list times out. The session file's topics (`topic_sessions`
    /// on `agent.list`) fill the list at once, with no problem line, and open their chats.
    func testTopicsFillFromTheSessionFileWhileTheAgentIsBusy() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SESSIONS": "1", "HERDR_MOCK_TOPICS_FAIL_FIRST": "1000",
                                      "HERDR_MOCK_TOPICS_FAIL_CODE": "topics_timeout"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8), "the session file's topics are listed")
        XCTAssertEqual(diokan.label, "Diokan term sheet")
        XCTAssertTrue(row("t-board", in: app).exists)
        XCTAssertTrue(row("t-nippon", in: app).exists)
        // Kept: a negative check; the timed-out lists must have had time to answer.
        Thread.sleep(forTimeInterval: 3)
        XCTAssertFalse(app.descendants(matching: .any)["topics-problem"].exists,
                       "no problem line over the listed topics")
        attach(app, "topics-from-session-file")
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        XCTAssertTrue(app.staticTexts["Draft the term sheet comparison for Diokan."]
            .firstMatch.exists(within: 10), "the topic's conversation reads from its file")
    }

    /// herdr answers `topics_unsupported` while it does not find the agent in its pane for a
    /// moment. With topics in the session file that is not "no topics": Topics and its list stay.
    func testTopicsUnsupportedDoesNotHideTopicsTheSessionFileLists() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_SESSIONS": "1", "HERDR_MOCK_TOPICS_FAIL_FIRST": "1000",
                                      "HERDR_MOCK_TOPICS_FAIL_CODE": "topics_unsupported"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        app.buttons["terminal-refresh"].tap()
        // Kept: a negative check; the refused lists must have had time to answer.
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(app.buttons["chat-switch-topics"].isSelected, "Topics stays")
        XCTAssertTrue(diokan.exists, "and so does its list")
    }

    /// The topic's composer has the Inbox's pull-to-expand editor: three lines offer the
    /// handle, and a tap opens a taller editor.
    func testTopicComposerOffersTheExpandHandle() {
        let app = launch("chatview")
        openHerdrApp(app)
        _ = openTopics(app)
        let board = row("t-board", in: app)
        XCTAssertTrue(board.exists(within: 8))
        board.tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app))
        let field = app.textViews["topic-composer-input"]
        XCTAssertTrue(field.exists(within: 8))
        field.tap()
        field.typeText("one")
        field.waitForSettledFrame()
        let oneLine = field.frame
        field.typeText("\ntwo\nthree")
        _ = poll(5, every: 0.1) { field.frame.height > oneLine.height }
        field.waitForSettledFrame()
        let threeLines = field.frame
        XCTAssertGreaterThan(threeLines.height, oneLine.height)
        let handle = app.descendants(matching: .any)["composer-expand-handle"].firstMatch
        XCTAssertTrue(handle.exists(within: 3), "three lines offer the expand handle in a topic")
        handle.tap()
        _ = poll(5, every: 0.1) { field.frame.height > threeLines.height + 20 }
        XCTAssertGreaterThan(field.frame.height, threeLines.height + 20, "tapping the handle opens the editor")
        attach(app, "topics-composer-editor")
    }

    /// A message the Inbox handed the topic (`relay`) reads as the agent's text under "From
    /// Inbox", not as the owner's bubble, folded after about six lines until "Show all".
    func testAHandedOverMessageReadsFromTheInbox() {
        let app = launch("chatview", ["HERDR_MOCK_TOPICS_RELAY": "1"])
        openHerdrApp(app)
        _ = openTopics(app)
        let diokan = row("t-diokan", in: app)
        XCTAssertTrue(diokan.exists(within: 8))
        diokan.tap()
        XCTAssertTrue(topicChatOpen("Diokan term sheet", in: app))
        let from = app.staticTexts["chat-relay-from"].firstMatch
        XCTAssertTrue(from.exists(within: 10), "the handed-over message names its sender")
        XCTAssertEqual(from.label, "From Inbox")
        let toggle = app.buttons["chat-relay-toggle"].firstMatch
        XCTAssertTrue(toggle.exists(within: 5), "a long one is folded")
        XCTAssertEqual(toggle.label, "Show all")
        let relay = app.descendants(matching: .any)["chat-relay"].firstMatch
        let folded = relay.frame.height
        attach(app, "topics-relay-folded")
        toggle.tap()
        XCTAssertTrue(poll(5, every: 0.2) { toggle.label == "Show less" })
        XCTAssertTrue(poll(5, every: 0.2) { relay.frame.height > folded + 20 }, "Show all unfolds it")
    }

    /// The topic's composer is the Inbox's: Saved Prompts in Send's slot while the draft is
    /// empty, the paperclip's sheet with files and photos, a chip that uploads at once, and on
    /// Send the file posted as a Gram and named in the message the topic gets.
    func testATopicTakesAttachmentsLikeTheInbox() {
        let app = launch("chatview", ["HERDR_MOCK_PICKED_FILE": "1"])
        openHerdrApp(app)
        _ = openTopics(app)
        let board = row("t-board", in: app)
        XCTAssertTrue(board.exists(within: 8))
        board.tap()
        XCTAssertTrue(topicChatOpen("Q4 board pack", in: app))
        XCTAssertTrue(app.descendants(matching: .any)["topic-saved-prompts"].exists(within: 5),
                      "an empty draft offers Saved Prompts where Send goes, as in the Inbox")
        let paperclip = app.buttons["topic-attach-button"]
        XCTAssertTrue(paperclip.exists(within: 8), "the topic's composer has the paperclip")
        XCTAssertTrue(poll(10, every: 0.25) { paperclip.isEnabled }, "attach opens once the topics have loaded")
        paperclip.tap()
        let file = app.buttons["composer-attach-file"]
        XCTAssertTrue(file.exists(within: 5), "the paperclip opens the Inbox's attach sheet")
        XCTAssertTrue(app.buttons["composer-attach-photos"].exists, "with the photo library as well as files")
        file.tap()
        let chip = app.descendants(matching: .any)["topic-attachment"].firstMatch
        XCTAssertTrue(chip.exists(within: 10), "the picked file stages a chip")
        XCTAssertTrue(app.staticTexts["picked-notes.txt"].firstMatch.exists)
        attach(app, "topics-attachment-chip")

        let field = app.textViews["topic-composer-input"]
        field.tap()
        field.typeRedrawingOnlyTheComposer("Use these numbers", in: app)
        app.buttons["topic-send-button"].tap()
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Use these numbers"))
        XCTAssertTrue(sent.firstMatch.exists(within: 15), "the message reaches the topic")
        XCTAssertTrue(poll(15, every: 0.25) { !chip.exists }, "the chip clears once the file is delivered")
        let note = app.staticTexts["topic-send-note"]
        XCTAssertFalse(note.exists, "the send does not fail: \(note.exists ? note.label : "")")
        // What the topic accepted, not the optimistic bubble: the caption and how to fetch
        // the Gram that was posted (the mock's post answers id gp1).
        let sends = probe("topic-send-calls", in: app)
        XCTAssertTrue(poll(10, every: 0.3) { sends.label.contains("herdr gram get-file gp1") },
                      "the topic got the file's download reference: \(sends.label)")
        XCTAssertTrue(sends.label.hasPrefix("Use these numbers"), "with the caption first: \(sends.label)")
        XCTAssertEqual(gramPosts(in: app), 1, "one Gram, to the agent")
        XCTAssertTrue(probe("topic-gram-posts", in: app).label.contains("file=picked-notes.txt@"))
        attach(app, "topics-attachment-sent")
    }

    // MARK: The topic's draft (#852, #853, #854)

    /// herdr refuses the message before it reaches the topic (`invalid_params`, its size
    /// gate): nothing was sent, so the caption and the chip stay, and Send again sends the
    /// message with the Gram already posted, not a second one (#852).
    func testARefusedAttachmentMessageKeepsTheDraftAndItsGram() {
        let app = launch("chatview", ["HERDR_MOCK_PICKED_FILE": "1", "HERDR_MOCK_TOPICS_SEND_REFUSE": "invalid_params"])
        let chip = openTopicWithAFile("t-board", "Q4 board pack", in: app)
        let field = app.textViews["topic-composer-input"]
        field.tap()
        field.typeText("Use these numbers")
        app.buttons["topic-send-button"].tap()
        XCTAssertTrue(app.staticTexts["topic-send-note"].exists(within: 15), "the refusal is said")
        XCTAssertTrue(poll(10, every: 0.25) { (field.value as? String ?? "").contains("Use these numbers") },
                      "the caption comes back for a retry")
        XCTAssertTrue(chip.exists, "and the file stays")
        XCTAssertEqual(probe("topic-send-calls", in: app).label, "none", "the topic got nothing")
        // The probe refreshes every 0.3 s, so it can still show the state before the send.
        XCTAssertTrue(poll(5, every: 0.25) { gramPosts(in: app) == 1 }, "the file's Gram was posted once")

        app.buttons["topic-send-button"].tap()
        let sends = probe("topic-send-calls", in: app)
        XCTAssertTrue(poll(15, every: 0.3) { sends.label.contains("herdr gram get-file gp1") },
                      "the retry sends the message: \(sends.label)")
        XCTAssertTrue(sends.label.hasPrefix("Use these numbers"))
        XCTAssertTrue(poll(15, every: 0.25) { !chip.exists }, "the chip clears once it is delivered")
        XCTAssertEqual(gramPosts(in: app), 1, "the retry reuses the Gram it posted")
    }

    /// The topic's conversation cannot load, so a send could not be shown: Send posts no
    /// Gram and keeps the draft (#853), as the Inbox checks before it posts.
    func testATopicThatCannotShowTheSendPostsNoGram() {
        let app = launch("chatview", ["HERDR_MOCK_PICKED_FILE": "1", "HERDR_MOCK_TOPICS_TRANSCRIPT_STARTUP": "1000"])
        let chip = openTopicWithAFile("t-board", "Q4 board pack", in: app)
        let field = app.textViews["topic-composer-input"]
        field.tap()
        field.typeText("Use these numbers")
        app.buttons["topic-send-button"].tap()
        XCTAssertTrue(poll(20, every: 0.25) { (field.value as? String ?? "").contains("Use these numbers") },
                      "the caption comes back: the message was not sent")
        XCTAssertTrue(chip.exists, "and the file stays")
        XCTAssertEqual(probe("topic-gram-posts", in: app).label, "none", "no Gram for a message not sent")
        XCTAssertEqual(probe("topic-send-calls", in: app).label, "none")
    }

    /// herdrup#863: a caption that fits alone but not with its file's reference is refused
    /// before the file's Gram is posted; the caption and the file stay.
    func testAMessageTooLongWithItsFilePostsNoGram() {
        let bytes = 32_700
        let app = launch("chatview", ["HERDR_MOCK_PICKED_FILE": "1", "HERDR_MOCK_TOPICS_DRAFT_BYTES": "\(bytes)"])
        let chip = openTopicWithAFile("t-board", "Q4 board pack", in: app)
        app.buttons["topic-send-button"].tap()
        XCTAssertTrue(app.staticTexts["topic-send-note"].exists(within: 15), "the limit is said")
        XCTAssertEqual(probe("topic-gram-posts", in: app).label, "none", "no Gram for a message that cannot fit")
        XCTAssertEqual(probe("topic-send-calls", in: app).label, "none")
        XCTAssertTrue(chip.exists, "the file stays")
        let field = app.textViews["topic-composer-input"]
        XCTAssertTrue(poll(10, every: 0.25) { (field.value as? String ?? "").count == bytes }, "and so does the caption")
    }
}
