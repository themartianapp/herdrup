import UIKit
import XCTest

/// The omp Chat view (#481 owner, #482 guest), against `ChatMockTransport` (the `chatview`
/// mock: herdr-app is an omp agent blocked on "Merge #305 and update the servers?",
/// keephair a Claude agent) and `GuestMockTransport` with the guest transcript
/// (`guestchat`). Runs on iPhone and iPad alike.
final class ChatViewTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    /// `HERDR_MOCK_STILL` keeps every agent off "working" and `HERDR_STEADY_CARET` stops the
    /// hidden terminal's caret: a working spinner, a pulse or a blinking caret never lets
    /// XCUITest's idle wait finish (a minute per action). `still: false` keeps the working
    /// agents (keephair is only listed outside the Idle group while it works).
    private func launch(_ mock: String, _ environment: [String: String] = [:], still: Bool = true) -> XCUIApplication {
        var quiet = ["HERDR_STEADY_CARET": "1"]
        if still { quiet["HERDR_MOCK_STILL"] = "1" }
        return XCUIApplication.reused(mock: mock, environment: quiet.merging(environment) { _, new in new }, acrossConfigurations: true)
    }

    private func openAgent(_ name: String, in app: XCUIApplication) {
        // A portrait iPad puts the list away once an agent is picked.
        app.showSidebarIfHidden()
        let row = app.staticTexts[name].firstMatch
        XCTAssertTrue(row.exists(within: 12), "the home should list \(name)")
        row.tap()
    }

    private func turns(_ chat: XCUIElement) -> Int {
        Int((chat.value as? String ?? "").replacingOccurrences(of: "turns=", with: "")) ?? -1
    }

    /// The last on-screen button identified `id` (the chat is a plain stack: older turns'
    /// rows exist above the viewport too).
    private func visibleButton(_ id: String, in app: XCUIApplication) -> XCUIElement? {
        var found: XCUIElement?
        _ = poll(8, every: 0.3) {
            let all = app.buttons.matching(identifier: id).allElementsBoundByIndex
            found = all.last(where: { $0.isHittableOnScreen })
            return found != nil
        }
        return found
    }

    // MARK: - Owner

    // MARK: Up arrow to my previous message (owner decision 2026-11-06)

    /// `HERDR_MOCK_CHAT_ORIGINS=some`: on the newest page only the newest prompt is the owner's
    /// (the CI question and questions 38 and 40 are someone else's, 39 a guest's). The up arrow
    /// skips them, loads the older page and lands on question 37, the owner's previous message.
    func testUpArrowJumpsToMyPreviousMessageAcrossAnOlderPage() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let first = turns(chat)
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.exists(within: 8), "an owner turn is above (or older pages remain)")

        let target = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        let skipped = ["Synthetic question 40: is check 40 green?", "Synthetic question 39: is check 39 green?",
                       "Synthetic question 38: is check 38 green?", "Is the herdr fork's CI running again?"]
        // On screen: in the chat, below the foot of the pane's floating header (#1114), which rows
        // scroll under (its fade reaches past the foot; its accessibility frame includes the fade).
        let edge = app.descendants(matching: .any)["pane-header-edge"].firstMatch
        func visibleTop() -> CGFloat { edge.exists ? max(chat.frame.minY, edge.frame.maxY) : chat.frame.minY }
        func onScreen(_ element: XCUIElement) -> Bool {
            element.exists && !element.frame.isEmpty && chat.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.minY + 1))
                && element.frame.minY >= visibleTop() - 1
        }
        // The newest prompt may be above the screen or resting under the header (a tap lands on it
        // first), then question 37.
        var landed = false
        for _ in 0..<2 where !landed {
            up.tap()
            landed = poll(8, every: 0.3) { onScreen(target) }
        }
        XCTAssertTrue(landed, "the up arrow should reach question 37, past the other and guest turns")
        XCTAssertGreaterThan(turns(chat), first, "question 37 is on an older page, which the tap loaded")
        XCTAssertGreaterThanOrEqual(target.frame.minY, visibleTop() - 1,
                                    "the jump puts the owner's message below the header, not under it")
        XCTAssertLessThan(target.frame.minY - visibleTop(), chat.frame.height / 3,
                          "the jump puts the owner's message at the top of the chat")
        for text in skipped {
            let element = app.staticTexts[text].firstMatch
            XCTAssertFalse(element.exists && onScreen(element) && abs(element.frame.minY - target.frame.minY) < 1,
                           "never a jump to \(text)")
        }
        attach(app, "chat-previous-mine")
        XCTAssertTrue(app.buttons["chat-jump-latest"].exists(within: 4), "the down arrow comes back")
    }

    /// Review 18e5a606c8b8d005 F1: on the iPad the corner up arrow lies in the column's right
    /// resize band (a 44 pt full-height drag target) whenever the column fills the chat, as the
    /// default Wide does here. A tap on the arrow's centre must jump, not start a resize.
    func testUpArrowOverTheIPadColumnEdgeStillJumps() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the column resizer exists on regular width only")
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.exists(within: 8))
        let handle = app.descendants(matching: .any)["chat-width-handle-right"].firstMatch
        XCTAssertTrue(handle.exists(within: 5))
        func arrowInBand() -> Bool { handle.frame.contains(CGPoint(x: up.frame.midX, y: up.frame.midY)) }
        // A portrait iPad floats the sidebar over the chat, so the chat has the whole window and
        // Wide (1000) no longer fills it: drag the edge out to Full, where the arrow is in the band.
        if !arrowInBand() {
            let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 20, dy: 0)))
            _ = poll(5, every: 0.2) { arrowInBand() }
        }
        // The case under test: the arrow's centre is inside the handle's band.
        XCTAssertTrue(arrowInBand(),
                      "precondition: the arrow (\(up.frame)) sits in the resize band (\(handle.frame))")

        let target = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        let column = app.descendants(matching: .any)["chat-column"].firstMatch
        let width = column.exists ? column.frame.width : 0
        var landed = false
        // As on the iPhone: the first tap may stop at the newest prompt above the screen.
        for _ in 0..<2 where !landed {
            up.tap()
            landed = poll(8, every: 0.3) { target.exists && chat.frame.intersects(target.frame) }
        }
        attach(app, "chat-previous-mine-ipad")
        XCTAssertTrue(landed, "a tap on the arrow should jump to question 37, not grab the column edge")
        if column.exists { XCTAssertEqual(column.frame.width, width, accuracy: 0.5, "the tap must not resize the column") }
    }

    /// Review 18e58482c5fdb8ca F1: after the up arrow reached question 38, search moved the
    /// chat down to the CI question. Once search closes, the next tap goes to the owner's
    /// message just above what is on screen (question 40 or 39, both loaded), not on from
    /// question 38 to 37, which the old code fetched an older page for.
    func testUpArrowAfterSearchStartsFromWhatIsOnScreen() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.exists(within: 8))
        func atTop(_ text: String) -> Bool {
            let element = app.staticTexts[text].firstMatch
            return element.exists && !element.frame.isEmpty
                && element.frame.minY >= chat.frame.minY - 1 && element.frame.minY - chat.frame.minY < chat.frame.height / 3
        }
        let q38 = "Synthetic question 38: is check 38 green?"
        var reached = false
        for _ in 0..<6 where !reached {
            up.tap()
            reached = poll(3, every: 0.3) { atTop(q38) }
        }
        XCTAssertTrue(reached, "the up arrow should step up to question 38 on the newest page")
        let loaded = turns(chat)

        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("CI running again")
        expectation(for: NSPredicate(format: "label == %@", "1/1"), evaluatedWith: app.staticTexts["terminal-find-count"])
        waitForExpectations(timeout: 5)
        app.buttons["terminal-find"].tap()
        XCTAssertTrue(poll(5, every: 0.3) { !atTop(q38) }, "search moved the chat away from question 38")

        XCTAssertTrue(up.exists(within: 5))
        up.tap()
        let landed = poll(6, every: 0.3) {
            atTop("Synthetic question 40: is check 40 green?") || atTop("Synthetic question 39: is check 39 green?")
        }
        attach(app, "chat-previous-mine-after-search")
        XCTAssertTrue(landed, "the tap should land on the owner's message just above the screen")
        XCTAssertEqual(turns(chat), loaded, "no older page: question 37 was never the target")
    }

    /// Review 18e58fbbc4ef6e41 F2: the up arrow is waiting on an older page (held back 8 s) to
    /// reach question 37 when search opens. When the page lands, the chat stays where search left
    /// it: the old code went on to question 37. The term matches nothing: a match would pull the
    /// chat back to itself when the page lands and hide the stray jump (it did, CI 42297542162).
    func testSearchOpenedWhileTheUpArrowLoadsStopsTheJump() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some", "HERDR_MOCK_CHAT_OLDER_DELAY": "8"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let loaded = turns(chat)
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.exists(within: 8))
        // The newest prompt may be above the screen (a tap lands on it first); the next tap then
        // fetches the older page. Find opens only once that fetch is under way (review 18e590a31540072c).
        var loading = false
        for _ in 0..<2 where !loading {
            up.tap()
            loading = poll(4, every: 0.2) { up.exists && (up.value as? String) == "Loading earlier messages" }
        }
        XCTAssertTrue(loading, "the up arrow should be fetching the held-back older page")

        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("zebra quartz")
        // Kept: past the typing pause, so the search has run (and found nothing to move to);
        // the check below is that it did NOT move, which nothing on screen signals.
        Thread.sleep(forTimeInterval: 1.5)
        let q37 = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        XCTAssertFalse(q37.exists && chat.frame.intersects(q37.frame), "question 37 is still on the held-back page")

        XCTAssertTrue(poll(15, every: 0.3) { self.turns(chat) > loaded }, "the held-back older page lands")
        // Kept: the old code's jump glides for about 0.3 s after the page lands; the check
        // below is that no scroll to question 37 happened in that time.
        Thread.sleep(forTimeInterval: 1.5)
        attach(app, "chat-previous-mine-search-took-over")
        let shown = q37.exists && !q37.frame.isEmpty && chat.frame.intersects(q37.frame)
        XCTAssertFalse(shown, "search took over: the up arrow must not scroll to question 37")
        XCTAssertTrue(field.exists, "search is still open")
    }

    /// `HERDR_MOCK_CHAT_ORIGINS=none`: every prompt but the newest is someone else's. The up arrow
    /// pages through the whole history, finds nothing to stop at, and hides.
    func testUpArrowHidesWhenNoEarlierMessageIsMine() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "none"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.exists(within: 8), "older pages remain, so the arrow shows")
        var hidden = false
        for _ in 0..<3 where !hidden {
            if up.exists { up.tap() }
            hidden = poll(10, every: 0.3) { !up.exists }
        }
        XCTAssertTrue(hidden, "with no earlier owner message and no history left, the up arrow hides")
        XCTAssertEqual(turns(chat), 42, "the whole history was searched (40 filler turns, the CI turn, the newest)")
        attach(app, "chat-previous-mine-none")
    }

    /// An omp agent opens in Chat by default; the switch flips to the terminal and back.
    func testOmpAgentOpensInChatAndSwitches() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)

        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "an omp agent should open in Chat")
        XCTAssertTrue(app.buttons["chat-switch-chat"].isSelected, "Chat should be the selected segment")
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask"].exists(within: 8),
                      "the pending question should show as a card")
        attach(app, "chat-owner")

        app.buttons["chat-switch-terminal"].tap()
        XCTAssertTrue(chat.gone(within: 6), "Terminal should hide the chat")
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected)
        attach(app, "chat-owner-terminal")

        app.buttons["chat-switch-chat"].tap()
        XCTAssertTrue(chat.exists(within: 6), "Chat should come back")
    }

    /// Leaving Chat while it still scrolls tears its scroll observer down mid-scroll. The
    /// observer used to report "scrolling ended" during that teardown, writing Chat's state
    /// inside SwiftUI's graph update: an exclusivity abort (TestFlight crash, 1.2.1 (238),
    /// `ScrollActivityObserver.Coordinator.stop` from `dismantleUIView`). Flick, switch to the
    /// terminal at once, several times; the app must stay up and Chat must come back.
    func testLeavingChatWhileItStillScrollsDoesNotCrash() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "an omp agent should open in Chat")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        for round in 0..<4 {
            if round.isMultiple(of: 2) { chat.swipeDown(velocity: .fast) } else { chat.swipeUp(velocity: .fast) }
            app.buttons["chat-switch-terminal"].tap()
            XCTAssertEqual(app.state, .runningForeground, "leaving Chat mid-scroll must not crash (round \(round))")
            XCTAssertTrue(chat.gone(within: 6), "Terminal should hide the chat")
            app.buttons["chat-switch-chat"].tap()
            XCTAssertTrue(chat.exists(within: 6), "Chat should come back (round \(round))")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Owner report 2026-12-19: the tools panel an agent had open is open again when the
    /// reader goes to another agent and comes back (before: the rebuilt page closed it).
    func testToolsPanelStaysOpenPerAgentAcrossAgentSwitch() {
        let app = launch("chatview", still: false)
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        let toggle = app.buttons["chat-tools-toggle"].firstMatch
        XCTAssertTrue(toggle.exists(within: 8), app.debugDescription)
        toggle.tap()
        let panel = app.descendants(matching: .any)["chat-tools-panel"].firstMatch
        XCTAssertTrue(panel.exists(within: 5), "the tools panel should open")

        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if !pad {
            // The phone panel is a modal sheet; Back is behind it.
            app.buttons["chat-tools-close"].firstMatch.tap()
            XCTAssertTrue(panel.gone(within: 5))
            app.buttons["Back"].firstMatch.tap()
        }
        openAgent("keephair", in: app)
        XCTAssertTrue(app.terminalSurface.exists(within: 10), "keephair should open")
        XCTAssertTrue(panel.gone(within: 5), "another agent has its own (closed) panel")

        if !pad { app.buttons["Back"].firstMatch.tap() }
        openAgent("herdr-app", in: app)
        XCTAssertTrue(chat.exists(within: 10))
        if pad {
            XCTAssertTrue(panel.exists(within: 5), "herdr-app's tools panel should still be open")
        } else {
            XCTAssertTrue(panel.gone(within: 5), "on phone width, returning must not open a covering tools panel")
        }
    }

    /// Owner report 2026-12-30: a page in the panel started over when its chat was reopened.
    func testAPageKeepsRunningWhileItsChatIsClosed() {
        let app = launch("chatview", ["HERDR_SIDE_PANEL_FIXTURE": "page"], still: false)
        openAgent("herdr-app", in: app)
        let page = app.webViews.firstMatch
        // The first page of a fresh simulator took over 20 s to paint (run 52726708984, iPad).
        XCTAssertTrue(page.staticTexts["Not added yet"].exists(within: 60), app.debugDescription)
        // Each press is answered before the next: two quick ones can count as a double tap, which zooms.
        page.buttons["Add gift box"].tap()
        XCTAssertTrue(page.staticTexts["Added 1"].exists(within: 5))
        page.buttons["Add gift box"].tap()
        XCTAssertTrue(page.staticTexts["Added 2"].exists(within: 5))

        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if !pad {
            app.buttons["chat-tools-close"].firstMatch.tap()
            app.buttons["Back"].firstMatch.tap()
        }
        openAgent("keephair", in: app)
        XCTAssertTrue(page.gone(within: 8), "the page is out of sight with its chat")
        if !pad { app.buttons["Back"].firstMatch.tap() }
        openAgent("herdr-app", in: app)
        XCTAssertTrue(page.staticTexts["Added 2"].exists(within: 15), "the page should be as it was left")
        page.buttons["Add gift box"].tap()
        if !page.staticTexts["Added 3"].exists(within: 5) {
            // Seen once in 132 returns, for a press 0.15 s after the page was back (#1786).
            page.buttons["Add gift box"].tap()
            let answers = page.staticTexts["Added 3"].exists(within: 5)
            XCTFail("the press after the return was lost; the next one \(answers ? "counts" : "is lost too")")
        }
    }

    /// A Claude agent has no Chat: no switch, the terminal as before.
    func testClaudeAgentHasNoSwitch() {
        let app = launch("chatview", still: false)
        openAgent("keephair", in: app)
        XCTAssertTrue(app.terminalSurface.exists(within: 10), "a Claude agent opens its terminal")
        XCTAssertFalse(app.buttons["chat-switch-chat"].exists, "only omp agents get the switch")
        XCTAssertFalse(app.descendants(matching: .any)["chat-view"].firstMatch.exists)
    }

    /// #604: a just-started omp agent answers `transcript_unsupported` until omp's integration
    /// reports a session, then `transcript_unavailable` until its first turn. Chat must come
    /// back without restarting the app, once the transcript can be read. How long Chat stays
    /// hidden meanwhile depends on retry timing, so it is not asserted; before the fix it never
    /// came back (this test failed at that assertion).
    func testChatAppearsOnceAStartingOmpAgentHasATranscript() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_STARTUP":
            "transcript_unsupported,transcript_unsupported,transcript_unavailable"])
        openAgent("herdr-app", in: app)
        let chatSwitch = app.buttons["chat-switch-chat"]
        let chat = app.otherElements["chat-view"].firstMatch
        // An omp page that opens in Chat mounts no terminal until it knows Chat is refused
        // (`TerminalPaneContent.mountsTerminal`), and the terminal leaves again as soon as a
        // retry is answered: it shows only for the refused window, whose length is retry
        // timing. The page has opened once either surface is up.
        XCTAssertTrue(poll(10, every: 0.2) { app.terminalSurface.exists || chat.exists }, "the pane opens")
        XCTAssertTrue(chatSwitch.exists(within: 30),
                      "Chat should come back once the agent's transcript can be read")
        XCTAssertTrue(chat.exists(within: 10), "an omp agent opens in Chat")
        // The chat seen above may be the page's first guess, which the refusals still replace
        // with the terminal: read its turns only while it is there.
        XCTAssertTrue(poll(15, every: 0.5) { chat.exists && self.turns(chat) > 0 },
                      "the conversation loads")
        attach(app, "chat-after-startup")
    }

    /// Settings shows the default (Chat); with Terminal chosen, omp agents open in the
    /// terminal, the switch still offering Chat.
    func testSettingsDefaultDecidesWhereOmpOpens() {
        let app = launch("chatview")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.exists(within: 10))
        settings.tap()
        // Preferences › "Agents open in" is an inline menu picker on the root list
        // (proposal B, #572): the iPhone root and the iPad sidebar alike.
        let picker = app.buttons["settings-omp-opens-in"]
        XCTAssertTrue(picker.exists(within: 6), "Settings should offer the omp default")
        var scrolls = 0
        while !app.frame.contains(picker.frame), scrolls < 6 {
            app.swipeUp()
            scrolls += 1
        }
        XCTAssertEqual(picker.value as? String, "Chat", "Chat should be the default")
        // The menu's items exist before its open animation settles; a tap in that window
        // lands on the dismissing backdrop and closes the menu without choosing (seen on
        // CI for #587, #597, #612). Tap the item once it is hittable, and open the menu
        // again if the first choice did not take. Ask for hittability only once the item has
        // a frame: on a zero-size item still animating in, `isHittable` records a failure
        // ("Activation point invalid") instead of answering false (#627 run 41841861442).
        for _ in 0..<2 where picker.value as? String != "Terminal" {
            picker.tap()
            let terminalChoice = app.buttons["Terminal"].firstMatch
            XCTAssertTrue(poll(5, every: 0.2) {
                terminalChoice.isHittableOnScreen
            }, "the menu should offer Terminal")
            terminalChoice.tap()
            _ = poll(3, every: 0.3) { picker.value as? String == "Terminal" }
        }
        XCTAssertEqual(picker.value as? String, "Terminal", "the picker should now read Terminal")
        attach(app, "chat-settings")

        let terminalFirst = launch("chatview", ["HERDR_MOCK_CHAT_OPENS_IN": "terminal"])
        openAgent("herdr-app", in: terminalFirst)
        let terminal = terminalFirst.buttons["chat-switch-terminal"]
        XCTAssertTrue(terminal.exists(within: 10), "an omp agent still offers the switch")
        XCTAssertTrue(terminal.isSelected, "with Terminal the default, the page opens in the terminal")
        XCTAssertFalse(terminalFirst.descendants(matching: .any)["chat-view"].firstMatch.exists)
    }

    /// Scrolling to the top loads older turns.
    func testScrollingUpLoadsOlderTurns() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let first = turns(chat)
        var loaded = false
        for _ in 0..<12 where !loaded {
            chat.swipeDown(velocity: .fast)
            loaded = poll(2, every: 0.3) { self.turns(chat) > first }
        }
        XCTAssertTrue(loaded, "scrolling to the top should load an older page (had \(first) turns)")
    }

    /// Review of #672 (P2): `.background` unmounts the chat (`ScenePhase.mountsChat`) while Find
    /// stays open in the pane. The remounted chat must still land once Find closes: before, its
    /// landing task was keyed on `model.loaded` alone, returned early with Find open and never
    /// reran, so it stayed unlanded (no older pages, no jump arrows) for good.
    func testChatLandsWhenFindClosesAfterABackgroundRoundTrip() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        app.buttons["terminal-find"].tap()
        XCTAssertTrue(app.textFields["terminal-find-field"].exists(within: 5))

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(chat.exists(within: 10), "the chat remounts on return")
        XCTAssertTrue(app.textFields["terminal-find-field"].exists(within: 5), "Find survived")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the remounted chat reloads")

        app.buttons["terminal-find"].tap()
        XCTAssertTrue(app.buttons["chat-jump-previous-mine"].exists(within: 8),
                      "the up arrow shows only once the chat has landed")
        let first = turns(chat)
        var loaded = false
        for _ in 0..<12 where !loaded {
            chat.swipeDown(velocity: .fast)
            loaded = poll(2, every: 0.3) { self.turns(chat) > first }
        }
        XCTAssertTrue(loaded, "a landed chat loads an older page at the top (had \(first) turns)")
        XCTAssertTrue(app.buttons["chat-jump-latest"].exists(within: 4), "the down arrow shows")
    }

    /// #711, a regression from #672: `.background` unmounts the chat (`ScenePhase.mountsChat`).
    /// Its sheets were ChatView `@State` presented by ChatView, so a note open when the app went
    /// to the background was gone on return. The page keeps and presents them (`chatSheets`).
    func testOpenNoteSheetSurvivesABackgroundRoundTrip() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_FOLD_AGENTS": "0"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let note = app.buttons["chat-agent-sender"].firstMatch
        XCTAssertTrue(note.exists(within: 8), app.debugDescription)
        for _ in 0..<8 where !note.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(note.isHittableOnScreen, "the newest turn's agent message sender should come into view")
        note.tap()
        let sheet = app.descendants(matching: .any)["chat-note-sheet"].firstMatch
        let done = app.buttons["chat-note-done"]
        XCTAssertTrue(sheet.exists(within: 5), app.debugDescription)
        XCTAssertTrue(done.exists)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(sheet.exists(within: 5), "the note sheet stays open across the background")
        XCTAssertTrue(done.exists, "the same sheet, with its Done")

        done.tap()
        XCTAssertTrue(sheet.gone(within: 5), app.debugDescription)
        XCTAssertTrue(chat.exists(within: 10), "the chat remounted under the sheet")
    }

    /// `HERDR_MOCK_CHAT_BOARD=1` (owner design A1 and S1 and the fold, 2026-12-29): neighbouring
    /// agent messages share one closed line that opens in place, a long message opens in place,
    /// this agent's answer stands under the message it answers, a background job is one line that
    /// says how it ended, and the status line opens and closes the board. Each state is attached
    /// as a picture; the `chat-board` shard takes them on any device.
    func testAgentMessagesFoldAndTheStatusLineOpensTheBoard() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_BOARD": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        func fold(_ words: String) -> XCUIElement {
            app.buttons.matching(identifier: "chat-agent-group-toggle")
                .matching(NSPredicate(format: "label BEGINSWITH %@", words)).firstMatch
        }
        /// Scrolls up until `element` can be pressed: on a phone the header's Chat and Terminal
        /// switch floats over the first rows, and a press there switches to the terminal.
        func bringDown(_ element: XCUIElement) {
            let header = app.buttons["Terminal"].firstMatch.frame.maxY
            for _ in 0..<8 where !element.isHittableOnScreen || element.frame.minY < header { chat.swipeDown(velocity: .slow) }
        }
        let later = fold("4 messages with herdrup-ci, Gitmoot and isim")
        XCTAssertTrue(later.exists(within: 8), app.debugDescription)
        let earlier = fold("3 messages with isim and jarvis")
        XCTAssertTrue(earlier.exists(within: 5), app.debugDescription)
        for _ in 0..<8 where !earlier.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(earlier.label.hasSuffix("collapsed"), earlier.label)
        XCTAssertFalse(app.descendants(matching: .any)["chat-agent-messages"].exists, "messages start folded")
        attach(app, "chat-board-closed")

        XCTAssertTrue(app.buttons.matching(identifier: "chat-job")
            .matching(NSPredicate(format: "label BEGINSWITH 'Background job finished'")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(identifier: "chat-job")
            .matching(NSPredicate(format: "label BEGINSWITH 'Background job ended'")).firstMatch.exists)
        let failedJob = app.buttons.matching(identifier: "chat-job")
            .matching(NSPredicate(format: "label BEGINSWITH 'Background job failed'")).firstMatch
        XCTAssertTrue(failedJob.waitForHittable(timeout: 5), app.debugDescription)
        failedJob.tap()
        let sheet = app.descendants(matching: .any)["chat-note-sheet"].firstMatch
        XCTAssertTrue(sheet.exists(within: 5), app.debugDescription)
        sheet.waitForSettledFrame()
        attach(app, "chat-board-job-open")
        app.buttons["chat-note-done"].tap()
        XCTAssertTrue(sheet.gone(within: 5))

        bringDown(earlier)
        XCTAssertTrue(earlier.waitForHittable(timeout: 5), app.debugDescription)
        earlier.waitForSettledFrame()
        let place = earlier.frame.minY
        earlier.tap()
        XCTAssertTrue(poll(5, every: 0.2) { earlier.label.hasSuffix("expanded") }, "the messages open")
        XCTAssertTrue(app.descendants(matching: .any)["chat-agent-messages"].firstMatch.exists(within: 5))
        earlier.waitForSettledFrame()
        XCTAssertEqual(earlier.frame.minY, place, accuracy: 2, "the line stays under the finger")
        attach(app, "chat-board-group-open")

        let more = app.buttons["chat-agent-more"].firstMatch
        XCTAssertTrue(more.exists(within: 5), app.debugDescription)
        bringDown(more)
        XCTAssertEqual(more.value as? String, "Collapsed")
        more.tap()
        XCTAssertTrue(poll(8, every: 0.2) { more.value as? String == "Expanded" }, "the cut message is read whole")
        let answer = app.descendants(matching: .any)["chat-agent-reply"].firstMatch
        XCTAssertTrue(answer.exists(within: 5), app.debugDescription)
        XCTAssertGreaterThan(answer.frame.minY, more.frame.minY, "the answer stands under its message")
        attach(app, "chat-board-message-open")

        bringDown(earlier)
        earlier.tap()
        XCTAssertTrue(poll(5, every: 0.2) { earlier.label.hasSuffix("collapsed") }, "the messages close")
        XCTAssertTrue(answer.gone(within: 5))

        // What the agent's helpers wrote is one card: a line for each, opened by a press.
        let helpers = app.buttons.matching(identifier: "chat-helper")
        let review = helpers.element(boundBy: 1)
        XCTAssertTrue(review.exists(within: 5), app.debugDescription)
        for _ in 0..<8 where !review.isHittableOnScreen { chat.swipeUp(velocity: .slow) }
        XCTAssertEqual(helpers.count, 2, "one line for each helper: \(app.debugDescription)")
        XCTAssertTrue(helpers.element(boundBy: 0).label.hasPrefix("MermaidRender, finished"), helpers.element(boundBy: 0).label)
        XCTAssertTrue(review.label.hasPrefix("AppHeadReview, still working"), review.label)
        XCTAssertTrue(review.label.contains("The search is fine too."), "the last it said: \(review.label)")
        attach(app, "chat-board-helpers")
        review.tap()
        let said = app.descendants(matching: .any).matching(identifier: "chat-helper-message")
        XCTAssertTrue(poll(5, every: 0.2) { said.count == 2 }, "a press shows all it wrote: \(app.debugDescription)")
        attach(app, "chat-board-helper-open")
        bringDown(review)
        review.tap()
        XCTAssertTrue(poll(5, every: 0.2) { said.count == 0 }, "the messages close")
        XCTAssertTrue(app.buttons.matching(identifier: "chat-note")
            .matching(NSPredicate(format: "label BEGINSWITH 'Code check finished'")).firstMatch.exists)

        let status = app.buttons["chat-status-line"]
        XCTAssertTrue(status.waitForHittable(timeout: 5), app.debugDescription)
        status.tap()
        let board = app.descendants(matching: .any)["chat-status-board"].firstMatch
        XCTAssertTrue(board.exists(within: 5), app.debugDescription)
        attach(app, "chat-board-status-open")
        status.tap()
        XCTAssertTrue(board.gone(within: 5), "the status line closes the board")
    }

    /// What other people wrote stands on the left under their name and how they wrote it; a long
    /// message folds, and keeps its line breaks when it opens (owner 2026-12-31, option 1).
    func testGuestMessagesStandOnTheLeftWithNameAndApp() {
        let app = launch("chatview", ["HERDR_MOCK_GUEST_MESSAGES": "1", "HERDR_MOCK_SHARE_LINKS": "1",
                                      "HERDR_MOCK_ACCOUNT_PEOPLE": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let senders = app.descendants(matching: .any).matching(identifier: "chat-guest-sender")
        func sender(_ start: String) -> XCUIElement {
            senders.matching(NSPredicate(format: "label BEGINSWITH %@", start)).firstMatch
        }
        for start in ["Kira, via AI app, ", "Maya, via HerdrUp, ", "Nike, via Claude, "] {
            XCTAssertTrue(sender(start).exists(within: 8), "\(start)\n\(app.debugDescription)")
        }
        XCTAssertEqual(senders.count, 3, "the owner's own message has no name over it")
        attach(app, "guest-messages-newest")

        let more = app.buttons["chat-guest-more"].firstMatch
        XCTAssertTrue(more.exists(within: 5), "the long message folds")
        for _ in 0..<8 where !more.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(more.waitForHittable(timeout: 5), app.debugDescription)
        more.waitForSettledFrame()
        XCTAssertEqual(more.label, "Show more")
        XCTAssertLessThan(sender("Nike").frame.minX, chat.frame.midX, "a guest stands on the left")
        attach(app, "guest-messages-folded")
        let fullText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "no terminal.\n2. Every error")).firstMatch
        XCTAssertFalse(fullText.exists)
        more.tap()
        XCTAssertTrue(fullText.exists(within: 5), "the open message keeps its line breaks")
        XCTAssertTrue(poll(5, every: 0.2) { more.label == "Show less" })
        attach(app, "guest-messages-open")
    }

    /// A guest sees their own messages without a name, the owner by name only, and never which
    /// AI app another guest uses.
    func testAGuestSeesTheOwnerAndOtherGuestsOnTheLeft() {
        let app = launch("guestchat", ["HERDR_MOCK_GUEST_MESSAGES": "1"])
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 12))
        let senders = app.descendants(matching: .any).matching(identifier: "chat-guest-sender")
        XCTAssertTrue(senders.matching(NSPredicate(format: "label BEGINSWITH 'Noor, via AI app, '"))
            .firstMatch.exists(within: 8), app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chat-user-bubble")
            .matching(NSPredicate(format: "label CONTAINS 'Looks good on my phone'")).firstMatch.exists,
                      "the reader's own message is on the right")
        // The owner wrote several messages; how many are drawn depends on the screen.
        XCTAssertEqual(senders.matching(NSPredicate(format: "NOT (label BEGINSWITH 'Jerry, ' OR label BEGINSWITH 'Noor, ')")).count, 0,
                       "the reader's own message has no name over it\n\(app.debugDescription)")
        XCTAssertEqual(senders.matching(NSPredicate(format: "label CONTAINS 'via'")).count, 1,
                       "the owner has a name and a time only")
        attach(app, "guest-messages-as-a-guest")
    }

    /// `HERDR_MOCK_JOB_TIMELINE=1` (owner pick, 2026-12-29): a running job's reports share one
    /// timeline rail, long runs fold middle reports behind "N more reports", and tapping a report
    /// opens the note sheet with the command and full output. Attaches pictures on iPhone and iPad.
    func testJobTimelineFoldsOpensSheetAndAttachesPictures() {
        let app = launch("chatview", ["HERDR_MOCK_JOB_TIMELINE": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let timeline = app.descendants(matching: .any)["chat-timeline"].firstMatch
        XCTAssertTrue(timeline.exists(within: 8), app.debugDescription)
        attach(app, "job-timeline-closed")

        let more = app.buttons["chat-timeline-more"].firstMatch
        XCTAssertTrue(more.exists(within: 5), app.debugDescription)
        for _ in 0..<8 where !more.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(more.waitForHittable(timeout: 5), app.debugDescription)
        XCTAssertTrue(more.label.contains("12 more reports"), more.label)
        XCTAssertTrue(more.label.hasSuffix("collapsed"), more.label)
        more.tap()
        XCTAssertTrue(poll(5, every: 0.2) { more.label.hasSuffix("expanded") }, "folded reports should open")
        more.waitForSettledFrame()
        attach(app, "job-timeline-fold-open")

        let report = app.buttons.matching(identifier: "chat-timeline-report")
            .matching(NSPredicate(format: "label CONTAINS '120 of 280 tests passed'")).firstMatch
        XCTAssertTrue(report.exists(within: 5), app.debugDescription)
        for _ in 0..<8 where !report.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(report.waitForHittable(timeout: 5), app.debugDescription)
        report.tap()
        let sheet = app.descendants(matching: .any)["chat-note-sheet"].firstMatch
        XCTAssertTrue(sheet.exists(within: 5), app.debugDescription)
        sheet.waitForSettledFrame()
        attach(app, "job-timeline-report-sheet")
        app.buttons["chat-note-done"].tap()
        XCTAssertTrue(sheet.gone(within: 5))

        for _ in 0..<8 where !more.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(more.waitForHittable(timeout: 5), app.debugDescription)
        more.tap()
        XCTAssertTrue(poll(5, every: 0.2) { more.label.hasSuffix("collapsed") }, "folded reports should close")
    }
    /// With "Fold agent messages" off, messages stand open and only updates that need no answer
    /// share one closed line.
    func testQuietUpdatesFoldWhenAgentMessagesDoNot() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_BOARD": "1", "HERDR_MOCK_CHAT_FOLD_AGENTS": "0"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let quiet = app.buttons["chat-quiet-toggle"].firstMatch
        XCTAssertTrue(quiet.exists(within: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["chat-agent-group-toggle"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["chat-agent-messages"].firstMatch.exists(within: 5))
        for _ in 0..<8 where !quiet.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(quiet.label.contains("3 quiet updates"), quiet.label)
        XCTAssertEqual(quiet.value as? String, "Collapsed")
        quiet.tap()
        XCTAssertTrue(poll(5, every: 0.2) { quiet.value as? String == "Expanded" }, "the quiet updates open")
        attach(app, "chat-board-quiet-open")
        quiet.tap()
        XCTAssertTrue(poll(5, every: 0.2) { quiet.value as? String == "Collapsed" }, "the quiet updates close")
    }


    /// `HERDR_MOCK_CHAT_MATH=1`: a reply's TeX is typeset, not shown as source. The display
    /// formula is its own element read as its LaTeX; the owner's sentence (inline `$…$`) and
    /// a table cell's formula are read with theirs; prices and `$HOME` stay prose. The labels
    /// read the LaTeX whether or not SwiftMath drew it, so each formula is found by the
    /// identifier only the typeset branch sets (`chat-math`, `chat-math-inline`), and none is
    /// left showing its source (`chat-math-source`).
    func testRepliesDrawMathFormulas() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_MATH": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let display = app.descendants(matching: .any)["chat-math"].firstMatch
        XCTAssertTrue(display.exists(within: 8), app.debugDescription)
        for _ in 0..<10 where !display.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(display.isHittableOnScreen, "the display formula should come into view")
        XCTAssertEqual(display.label,
                       "\\text{CF} = \\frac{E_{\\text{year}}}{P_{\\text{rated}} \\times 8{,}760\\,\\text{h}}",
                       "the display formula reads as its LaTeX")

        XCTAssertFalse(app.descendants(matching: .any)["chat-math-source"].exists,
                       "the display formula is typeset, not shown as its source")

        let sentence = app.descendants(matching: .any).matching(identifier: "chat-math-inline")
            .matching(NSPredicate(format: "label CONTAINS %@", "\\frac{\\text{equivalent hours}}{8{,}760}")).firstMatch
        XCTAssertTrue(sentence.exists, "the owner's sentence holds a typeset inline formula")
        XCTAssertFalse(sentence.label.contains("$\\text{CF}"), "the formula is drawn, not shown with its dollars")

        let table = app.descendants(matching: .any)["chat-markdown-table"].firstMatch
        XCTAssertTrue(table.exists, "the reply's table is a table")
        XCTAssertTrue(table.descendants(matching: .any).matching(identifier: "chat-math-inline")
            .matching(NSPredicate(format: "label CONTAINS %@", "\\frac{2{,}978}{8{,}760}")).firstMatch.exists,
                      "the cell's formula is typeset in the cell")

        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "between $5 and $10 per MWh"))
            .firstMatch.exists, "prices stay prose")

        display.waitForSettledFrame()
        attach(app, "chat-math")
    }

    /// At the largest Chat text size (24 pt) the owner's inline formula is wider than an
    /// iPhone's column at its natural size: it is drawn smaller, inside the column, and the
    /// table cell's formula inside its table, instead of running past the edge.
    func testInlineFormulasFitTheirColumnAtTheLargestTextSize() {
        let app = XCUIApplication.forUITest()
        app.launchArguments += ["-chat.fontSize", "24"]
        app.launchEnvironment.merge(["HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1", "HERDR_MOCK_CHAT_MATH": "1",
                                     "HERDR_SCREENSHOT_MOCK": "chatview"]) { _, new in new }
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let sentence = app.descendants(matching: .any).matching(identifier: "chat-math-inline")
            .matching(NSPredicate(format: "label CONTAINS %@", "\\frac{\\text{equivalent hours}}{8{,}760}")).firstMatch
        XCTAssertTrue(sentence.exists(within: 8), app.debugDescription)
        for _ in 0..<10 where !sentence.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(sentence.waitForHittable(timeout: 2), "the owner's sentence should come into view")
        sentence.waitForSettledFrame()
        XCTAssertLessThanOrEqual(sentence.frame.maxX, chat.frame.maxX + 0.5,
                                 "the inline formula stays inside the column: \(sentence.frame) in \(chat.frame)")

        let table = app.descendants(matching: .any)["chat-markdown-table"].firstMatch
        let cell = table.descendants(matching: .any).matching(identifier: "chat-math-inline")
            .matching(NSPredicate(format: "label CONTAINS %@", "\\frac{2{,}978}{8{,}760}")).firstMatch
        XCTAssertTrue(cell.exists, "the table cell's formula is typeset")
        XCTAssertLessThanOrEqual(cell.frame.width, table.frame.width,
                                 "the cell's formula fits its table: \(cell.frame) in \(table.frame)")
        attach(app, "chat-math-largest-text")
    }

    /// `HERDR_MOCK_CHAT_CALLOUTS=1`: omp's `:::` block directives draw as blocks, not as their
    /// source. The titled warning is a callout card with its title, the details block opens on
    /// a tap, the tabs' sections show their labels, and no `:::` marker is left in the reply.
    func testRepliesDrawDirectiveBlocks() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_CALLOUTS": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let warning = app.descendants(matching: .any)["chat-markdown-callout-warning"].firstMatch
        XCTAssertTrue(warning.exists(within: 8), app.debugDescription)
        for _ in 0..<10 where !warning.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(warning.isHittableOnScreen, "the warning callout should come into view")
        XCTAssertTrue(warning.staticTexts["Only some agents can sleep at first"].exists,
                      "the callout shows its title")
        XCTAssertTrue(app.descendants(matching: .any)["chat-markdown-callout-tip"].exists,
                      "the untitled tip is a callout too")

        let markers = app.staticTexts.matching(NSPredicate(format: "label CONTAINS ':::'"))
        XCTAssertEqual(markers.count, 0, "no directive marker is shown as text")

        let details = app.descendants(matching: .any)["chat-markdown-details"].firstMatch
        XCTAssertTrue(details.exists, "the details block is drawn")
        let hidden = app.staticTexts["The second install reads the manifest the first one wrote."]
        XCTAssertFalse(hidden.exists, "details start folded")
        for _ in 0..<10 where !details.isHittableOnScreen { chat.swipeUp(velocity: .slow) }
        details.tap()
        XCTAssertTrue(hidden.exists(within: 3), "a tap opens the details block")

        for _ in 0..<10 where !app.staticTexts["macOS"].isHittableOnScreen { chat.swipeUp(velocity: .slow) }
        XCTAssertTrue(app.staticTexts["Linux"].exists && app.staticTexts["macOS"].exists,
                      "each tab shows as a titled section")
        attach(app, "chat-directive-blocks")
    }

    /// A partially hidden row can report hittable under the floating header. Settle the
    /// scroll first, then use a measured drag near the target: a full swipe can jump
    /// straight from under the header to behind the composer at large text sizes.
    private func bringIntoChat(_ item: XCUIElement, in chat: XCUIElement, app: XCUIApplication,
                               file: StaticString = #filePath, line: UInt = #line) {
        let header = app.descendants(matching: .any)["chat-switch"].firstMatch
        let composer = app.descendants(matching: .any)["composer-card"].firstMatch
        for _ in 0..<40 {
            guard item.exists else {
                chat.swipeDown(velocity: .default)
                continue
            }
            item.waitForSettledFrame()
            let bounds = chat.frame
            let top = (header.frameOnScreen?.maxY ?? bounds.minY + 120) + 8
            let bottom = (composer.frameOnScreen?.minY ?? bounds.maxY) - 8
            let height = bottom - top
            let frame = item.frame
            let visibleHeight = min(frame.height, height * 0.8)
            if frame.minY >= top, frame.minY + visibleHeight <= bottom, item.isHittableOnScreen { return }
            let delta = top + (height - visibleHeight) / 2 - frame.minY
            if abs(delta) > height {
                if delta > 0 { chat.swipeDown(velocity: .default) }
                else { chat.swipeUp(velocity: .default) }
                continue
            }
            let dy = max(-height * 0.7, min(height * 0.7, delta))
            let start = chat.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: bounds.width / 2, dy: (top + bottom - dy) / 2 - bounds.minY))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        XCTFail("Expected \(item) between header and composer", file: file, line: line)
    }

    /// `HERDR_MOCK_CHAT_VISUALS=1`: renders `:::chart` (line, bars, ranking, parts, change,
    /// timeline, heatmap), `:::stats`, `:::steps`, and `:::tree` with no raw `:::` markers,
    /// verifies the chart menu toggles "Show as table", and captures evidence screenshots.
    func testRepliesDrawChartsAndVisualBlocks() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_VISUALS": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let lineChart = app.descendants(matching: .any)["chat-chart-line"].firstMatch
        XCTAssertTrue(lineChart.exists(within: 8), app.debugDescription)
        bringIntoChat(lineChart, in: chat, app: app)
        XCTAssertLessThanOrEqual(lineChart.frame.maxX, chat.frame.maxX + 1.0,
                                 "line chart fits the column: \(lineChart.frame) in \(chat.frame)")

        // Tapping the chart shows the readout in the header's place without shifting the chart.
        let frameBeforeTap = lineChart.frame
        lineChart.tap()
        lineChart.waitForSettledFrame()
        XCTAssertEqual(lineChart.frame.minY, frameBeforeTap.minY, accuracy: 1.5,
                       "inspecting a chart must not shift it vertically")
        lineChart.tap()

        // Holding a chart and dragging reads its values; the chat must not scroll meanwhile.
        bringIntoChat(lineChart, in: chat, app: app)
        let held = lineChart.frame
        lineChart.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4))
            .press(forDuration: 0.6, thenDragTo:
                    lineChart.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.8)))
        lineChart.waitForSettledFrame()
        XCTAssertEqual(lineChart.frame.minY, held.minY, accuracy: 1.5,
                       "scrubbing a chart must not scroll the chat")

        let markers = app.staticTexts.matching(NSPredicate(format: "label CONTAINS ':::'"))
        XCTAssertEqual(markers.count, 0, "no directive marker is shown as text")

        let stats = app.descendants(matching: .any)["chat-markdown-stats"].firstMatch
        XCTAssertTrue(stats.exists, "stats block is drawn")
        attach(app, "chat-visuals-01-line-stats")

        let menu = app.buttons["chat-chart-menu-line"].firstMatch
        if menu.exists && menu.isHittableOnScreen {
            menu.tap()
            let showAsTable = app.buttons["Show as table"].firstMatch
            if showAsTable.exists(within: 3) {
                showAsTable.tap()
                XCTAssertTrue(app.descendants(matching: .any)["chat-markdown-table"].firstMatch.exists(within: 3),
                              "Show as table replaces the chart with its data table")
                menu.tap()
                let showAsChart = app.buttons["Show as chart"].firstMatch
                if showAsChart.exists(within: 3) { showAsChart.tap() }
            }
        }

        // Scroll through every chart type, hostile case, steps, and tree, attaching screenshots.
        let checkpoints: [(String, String)] = [
            ("chat-chart-bars", "chat-visuals-02-bars-stacked"),
            ("chat-chart-ranking", "chat-visuals-03-ranking-parts"),
            ("chat-chart-change", "chat-visuals-04-change-timeline"),
            ("chat-chart-heatmap", "chat-visuals-05-heatmap-scatter"),
            ("Hostile long labels", "chat-visuals-06-hostile-long-single"),
            ("Hostile 60 rows", "chat-visuals-07-hostile-60-neg-gaps"),
            ("chat-markdown-steps", "chat-visuals-08-steps-tree"),
        ]
        for (target, shotName) in checkpoints {
            let el = target.hasPrefix("chat-")
                ? app.descendants(matching: .any)[target].firstMatch
                : app.staticTexts[target].firstMatch
            for _ in 0..<18 where !el.isHittableOnScreen { chat.swipeUp(velocity: .slow) }
            XCTAssertTrue(el.exists, "expected \(target) to exist")
            attach(app, shotName)
        }
        XCTAssertTrue(app.descendants(matching: .any)["chat-markdown-tree"].firstMatch.exists,
                      "tree block is drawn")
    }

    /// At the largest Chat text size (24 pt), charts and stats stay within the column width
    /// without horizontal overflow.
    func testChartsFitAtLargestTextSize() {
        let app = XCUIApplication.forUITest()
        app.launchArguments += ["-chat.fontSize", "24"]
        app.launchEnvironment.merge(["HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1",
                                     "HERDR_MOCK_CHAT_VISUALS": "1", "HERDR_SCREENSHOT_MOCK": "chatview"]) { _, new in new }
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let lineChart = app.descendants(matching: .any)["chat-chart-line"].firstMatch
        XCTAssertTrue(lineChart.exists(within: 8), app.debugDescription)
        // Every one of these swipes starts on a chart once the first chart is on screen.
        bringIntoChat(lineChart, in: chat, app: app)
        XCTAssertLessThanOrEqual(lineChart.frame.maxX, chat.frame.maxX + 1.0,
                                 "line chart stays inside the column at 24 pt: \(lineChart.frame) in \(chat.frame)")
        attach(app, "chat-visuals-largest-text")
    }

    /// `HERDR_MOCK_CHAT_IMAGES=1`: inline reply images render thumbnails (including GIF fallback
    /// on `thumbnail_unavailable`), show a neutral fallback chip on `not_found`, and never render
    /// image syntax inside fenced code blocks.
    func testRepliesDrawInlineImagesAndFallbacks() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_IMAGES": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let firstImage = app.descendants(matching: .any)["chat-reply-image-open"].firstMatch
        XCTAssertTrue(firstImage.exists(within: 8), app.debugDescription)
        for _ in 0..<10 where !firstImage.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(firstImage.waitForHittable(timeout: 2), "the inline reply image should come into view")
        XCTAssertEqual(app.buttons.matching(identifier: "chat-reply-image-open").count, 2,
                       "both the PNG thumbnail and the GIF chunk-fallback image should load")

        firstImage.waitForSettledFrame()
        attach(app, "chat-inline-images")

        let fallback = app.descendants(matching: .any)["chat-reply-image-fallback"].firstMatch
        XCTAssertTrue(fallback.exists(within: 5), "missing image should show neutral fallback chip")
        for _ in 0..<6 where !fallback.isHittableOnScreen { chat.swipeUp(velocity: .slow) }
        XCTAssertTrue(fallback.waitForHittable(timeout: 2), "the fallback chip should come into view")
        // Always taken, so every device's attachment list is the same whatever its height.
        fallback.waitForSettledFrame()
        attach(app, "chat-inline-images-fallback")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Image file not found"))
            .firstMatch.exists, "fallback chip should explain missing file")

        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "mock-in-code.png"))
            .matching(identifier: "chat-reply-image-caption").firstMatch.exists,
                       "fenced code block image must never render as an inline image")
    }

    /// Tapping an inline reply image opens the 1C full-screen SwiftUI viewer with zoom,
    /// share, close, and the bottom 42×42 filmstrip across all images in the reply.
    func testRepliesImageOpensFullScreenViewerWithFilmstripAndZoom() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_IMAGES": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let firstImage = app.descendants(matching: .any)["chat-reply-image-open"].firstMatch
        XCTAssertTrue(firstImage.exists(within: 8), app.debugDescription)
        for _ in 0..<10 where !firstImage.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(firstImage.waitForHittable(timeout: 2))
        firstImage.tap()

        let viewer = app.descendants(matching: .any)["chat-image-viewer"].firstMatch
        XCTAssertTrue(viewer.exists(within: 5), "tapping a reply image opens the 1C viewer")
        XCTAssertTrue(app.buttons["chat-image-viewer-close"].exists(within: 3))
        let zoom = app.buttons["chat-image-viewer-zoom"]
        XCTAssertTrue(zoom.exists(within: 3))
        XCTAssertTrue(app.descendants(matching: .any)["chat-image-viewer-filmstrip"].exists(within: 3),
                      "multi-image replies show the bottom thumbnail filmstrip")

        let secondThumb = app.buttons["chat-image-viewer-thumb-1"]
        XCTAssertTrue(secondThumb.exists(within: 3))
        secondThumb.tap()
        XCTAssertTrue(secondThumb.isSelected, "tapping a filmstrip thumbnail switches images")

        zoom.tap()
        XCTAssertEqual(zoom.label, "Zoom out", "tapping zoom toggles zoomed state")
        attach(app, "chat-image-viewer-1c")

        app.buttons["chat-image-viewer-close"].tap()
        XCTAssertTrue(viewer.gone(within: 5), "Close dismisses the 1C image viewer")
    }

    /// `HERDR_MOCK_CHAT_IMAGES=web`: a web picture loads without a tap once it is on screen and
    /// not before, opens in the viewer, does not move the chat when it loads in full view, and a
    /// refused address shows why and its link. The app answers for the site itself
    /// (`MockWebImageURLProtocol`).
    func testRepliesShowWebPicturesOnceOnScreen() throws {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_IMAGES": "web"])
        let token = try XCTUnwrap(XCUIApplication.reuseToken)
        func asked(_ name: String) -> XCTDarwinNotificationExpectation {
            XCTDarwinNotificationExpectation(notificationName: UITestNotification.webImageAsked(name, token: token))
        }
        let latestAsked = asked("latest.png")
        let refusedAsked = asked("office.png")
        refusedAsked.isInverted = true
        let firstAskedEarly = asked("first.png")
        firstAskedEarly.isInverted = true

        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let pictures = app.buttons.matching(identifier: "chat-web-image-open")
        let latest = pictures.matching(NSPredicate(format: "label BEGINSWITH %@", "Latest chart")).firstMatch
        bringIntoChat(latest, in: chat, app: app)
        wait(for: [latestAsked], timeout: 5)

        let failed = app.descendants(matching: .any)["chat-web-image-failed"].firstMatch
        XCTAssertTrue(failed.exists(within: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Image from charts.internal"].exists)
        XCTAssertTrue(app.staticTexts["HerdrUp does not load pictures from this address."].exists)
        XCTAssertTrue(app.descendants(matching: .any)["chat-web-image-link"].firstMatch.exists)
        XCTAssertTrue(app.buttons["chat-web-image-retry"].exists)
        attach(app, "chat-web-images")

        wait(for: [firstAskedEarly, refusedAsked], timeout: 2)
        XCTAssertEqual(pictures.count, 1, "the picture far above is not loaded")

        latest.tap()
        XCTAssertTrue(app.buttons["chat-image-viewer-close"].exists(within: 5), "a tap opens the viewer")
        app.buttons["chat-image-viewer-close"].tap()
        XCTAssertTrue(app.buttons["chat-image-viewer-close"].gone(within: 5))

        // The first chart's answer waits until its placeholder rests in full view just below the
        // header: a picture that loads there grows downwards only.
        XCUIApplication.holdResizes(.hold, token: token)
        defer { XCUIApplication.holdResizes(.release, token: token) }
        let firstAsked = asked("first.png")
        let placeholder = app.descendants(matching: .any)["chat-web-image-loading"].firstMatch
        bringIntoChat(placeholder, in: chat, app: app)
        wait(for: [firstAsked], timeout: 5)
        let edge = app.descendants(matching: .any)["pane-header-edge"].firstMatch
        func belowHeader() -> CGFloat { placeholder.frame.minY - edge.frame.maxY }
        let middle = placeholder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        middle.press(forDuration: 0.1, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 4 - belowHeader())),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        placeholder.waitForSettledFrame()
        XCTAssertTrue((0...24).contains(belowHeader()), "the placeholder rests just below the header: \(belowHeader())")
        let top = placeholder.frame.minY

        XCUIApplication.holdResizes(.release, token: token)
        let first = pictures.matching(NSPredicate(format: "label BEGINSWITH %@", "First chart")).firstMatch
        XCTAssertTrue(first.exists(within: 5), "scrolling to the placeholder loads the picture")
        first.waitForSettledFrame()
        XCTAssertEqual(first.frame.minY, top, accuracy: 4, "the picture moves the chat as it loads")
    }

    /// The thought line and the steps line expand in detailed view.
    func testThoughtAndStepsExpand() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_SHOW_DETAILS": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        chat.swipeDown(velocity: .slow)

        guard let thought = visibleButton("chat-thought", in: app) else {
            return XCTFail("a work group on screen should show its thought")
        }
        thought.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-thought-open"].exists(within: 4),
                      "tapping the thought should show it whole")

        guard let steps = visibleButton("chat-steps", in: app) else {
            return XCTFail("a work group on screen should summarise its steps")
        }
        steps.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-steplist"].exists(within: 4),
                      "tapping the steps line should list them")
        attach(app, "chat-expanded")
    }

    /// Simple view is the default: finished work collapses to one plain-word line, failed
    /// steps, questions and failed runs stay visible, a running step shows the agent's
    /// sentence once (not duplicated by the working footer), and "Show details" in the chat's
    /// menu toggles the same conversation to detailed view and back.
    func testSimpleViewAndShowDetailsToggle() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_SIMPLE": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))

        // Running step shows the agent's own sentence once, without a duplicate working footer.
        let runningLine = app.buttons.matching(NSPredicate(
            format: "identifier == 'chat-work-simple' AND label CONTAINS %@", "Run supplier stock check"
        )).firstMatch
        XCTAssertTrue(runningLine.exists(within: 8), "simple view should show the live running step sentence")
        XCTAssertFalse(app.descendants(matching: .any)["chat-working"].exists,
                       "working footer must not duplicate the live running step")

        // Question and failed turn stay visible in simple view.
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask"].exists(within: 5),
                      "open question stays visible in simple view")
        XCTAssertTrue(app.descendants(matching: .any)["chat-turn-failed"].exists(within: 5),
                      "failed turn stays visible in simple view")

        // Finished work with a failed step reports the failure count in plain words.
        let failedSummary = app.buttons.matching(NSPredicate(
            format: "identifier == 'chat-work-simple' AND label CONTAINS %@", "Read a file, ran 2 commands · 1 failed"
        )).firstMatch
        XCTAssertTrue(failedSummary.exists(within: 5), "failed step count stays visible in simple view")

        attach(app, "chat-simple-view")

        // Scroll up to the first finished work group and verify tap opens the steps.
        let finishedSummary = app.buttons.matching(NSPredicate(
            format: "identifier == 'chat-work-simple' AND label CONTAINS %@", "Read 4 files, checked 2 web pages, changed 3 files"
        )).firstMatch
        bringIntoChat(finishedSummary, in: chat, app: app)
        finishedSummary.tap()
        let steps = app.descendants(matching: .any)["chat-steplist"]
        XCTAssertTrue(steps.exists(within: 4), "tapping the plain-word summary line should open the steps")
        bringIntoChat(finishedSummary, in: chat, app: app)
        finishedSummary.tap()
        XCTAssertTrue(steps.gone(within: 4), "a second tap should fold the steps again")

        // Toggle "Show details" from the chat's ⋯ menu and capture the same conversation.
        let menu = app.buttons["terminal-actions"].firstMatch
        XCTAssertTrue(menu.exists(within: 5))
        menu.tap()
        let showDetails = app.buttons["chat-toggle-details"].firstMatch
        XCTAssertTrue(showDetails.exists(within: 5), "chat menu should offer Show details")
        showDetails.tap()

        XCTAssertTrue(app.buttons["chat-steps"].firstMatch.exists(within: 5),
                      "detailed view should show the step-count header")
        XCTAssertTrue(app.buttons["chat-thought"].firstMatch.exists(within: 5),
                      "detailed view should show the thought disclosure")
        attach(app, "chat-details-view")

        // Toggle back to simple view via "Hide details".
        menu.tap()
        let hideDetails = app.buttons["chat-toggle-details"].firstMatch
        XCTAssertTrue(hideDetails.exists(within: 5))
        hideDetails.tap()
        XCTAssertTrue(app.buttons["chat-work-simple"].firstMatch.exists(within: 5),
                      "Hide details should return to simple view")
    }

    /// Tapping an option answers the question; the card then shows the choice.
    func testAnsweringTheQuestion() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let option = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(option.exists(within: 10), "the owner should get answer buttons")
        option.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-chosen"].exists(within: 8),
                      "the card should show the answer")
        XCTAssertFalse(app.buttons["chat-ask-option-0"].exists, "an answered question offers no buttons")
    }

    /// A `dismissable` question offers Dismiss next to its options; tapping it calls
    /// `agent.dismiss_ask` and the card reads Cancelled. Without the flag, no Dismiss.
    func testDismissingTheQuestion() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_DISMISS": "1"])
        openAgent("herdr-app", in: app)
        let dismiss = app.buttons["chat.ask.dismiss"]
        XCTAssertTrue(dismiss.exists(within: 10), "a dismissable question offers Dismiss")
        XCTAssertEqual(dismiss.label, "Dismiss")
        dismiss.tap()
        XCTAssertTrue(app.staticTexts["Cancelled"].exists(within: 8), "the dismissed question reads Cancelled")
        XCTAssertFalse(app.buttons["chat-ask-option-0"].exists, "a dismissed question offers no buttons")
        XCTAssertFalse(app.buttons["chat.ask.dismiss"].exists)
    }

    /// herdr says the question is already gone: the chat refreshes with no error.
    func testDismissingAnAnsweredQuestionRefreshesSilently() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_DISMISS": "1", "HERDR_MOCK_CHAT_DISMISS_ANSWER": "ask_mismatch"])
        openAgent("herdr-app", in: app)
        let dismiss = app.buttons["chat.ask.dismiss"]
        XCTAssertTrue(dismiss.exists(within: 10))
        dismiss.tap()
        XCTAssertTrue(app.buttons["chat-ask-option-0"].exists(within: 8))
        XCTAssertFalse(app.staticTexts["chat-ask-problem"].exists, "an ask already gone shows no failure")
    }

    func testQuestionWithoutDismissableOffersNoDismiss() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.buttons["chat-ask-option-0"].exists(within: 10))
        XCTAssertFalse(app.buttons["chat.ask.dismiss"].exists, "an older herdr sends no dismissable")
    }

    /// A server that cannot answer through the UI sends the owner to the terminal.
    func testRefusedAnswerOffersTheTerminal() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ANSWER": "ask_ui_not_found"])
        openAgent("herdr-app", in: app)
        let option = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(option.exists(within: 10))
        option.tap()
        let terminal = app.buttons["chat-ask-terminal"]
        XCTAssertTrue(terminal.exists(within: 8), "a refusal should offer Answer in Terminal")
        terminal.tap()
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected, "Answer in Terminal should switch to it")
    }

    /// New work in an open chat redraws the chat, not the whole page with its reply box; and
    /// agent search stays usable while that chat keeps growing.
    func testAGrowingChatDoesNotRedrawThePage() throws {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ANSWERED": "Yes, merge and deploy",
                                      "HERDR_MOCK_CHAT_GROWTH": "2", "HERDR_RENDER_COUNTERS": "1"], still: false)
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        let field = app.textViews["terminal-reply-input"].firstMatch
        XCTAssertTrue(field.waitForHittable(timeout: 10))
        field.tap()
        field.typeText("a draft kept while the agent works")
        Thread.sleep(forTimeInterval: 4)
        let before = app.rosterRenderCounts().panes
        XCTAssertGreaterThan(before, 0)
        let shown = turns(chat)
        // Chat polls every 3 s here, so this spans at least three answers with new work.
        Thread.sleep(forTimeInterval: 12)
        XCTAssertGreaterThan(turns(chat), shown, "the chat itself must show the new work")
        XCTAssertLessThanOrEqual(app.rosterRenderCounts().panes - before, 2, "the page redrew with the chat")

        let toggle = app.buttons["agent-search-toggle"].firstMatch
        if !toggle.waitForHittable(timeout: 2) { app.buttons["Back"].firstMatch.tap() }
        XCTAssertTrue(toggle.waitForHittable(timeout: 5))
        toggle.tap()
        let search = app.textFields["agent-search"].firstMatch
        XCTAssertTrue(search.waitForHittable(timeout: 5))
        search.typeText("llm")
        Thread.sleep(forTimeInterval: 7)
        search.typeText("-opt")
        XCTAssertEqual(search.value as? String, "llm-opt")
    }

    /// A message sent with a trailing space (an iOS keyboard suggestion adds one) is
    /// recorded trimmed by the agent; it must settle into ONE bubble, the transcript's, with
    /// no pending placeholder left beside it.
    func testSendWithTrailingSpaceReconcilesIntoOneBubble() throws {
        // Answered at launch: a blocked agent's reply goes to its menu as keys, not as a
        // prompt. Not `still`: an idle herdr-app would sit in the collapsed Idle section.
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ANSWERED": "Yes, merge and deploy"], still: false)
        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 10))
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 8))
        field.tap()
        field.typeText("Ship the fix ")
        let send = try XCTUnwrap(visibleButton("terminal-send-button", in: app), "the reply should be sendable")
        send.tap()

        // The composer clears on the tap itself (Send gives way to Saved Prompts), whatever
        // the send motion is still drawing.
        XCTAssertTrue(send.gone(within: 5), "the composer should clear when Send is tapped")

        // The placeholder (with its receipt) shows first; the transcript's copy replaces it.
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Ship the fix"))
        XCTAssertTrue(sent.firstMatch.exists(within: 10), "the chat should show the sent message")
        XCTAssertTrue(sent.firstMatch.waitForHittable(timeout: 5),
                      "the chat should follow the sent message to the bottom, on screen")
        // The bubble's identifier also reaches its receipt text, so wait on the bubble itself.
        let placeholder = app.descendants(matching: .any).matching(identifier: "chat-outgoing-message").firstMatch
        XCTAssertTrue(placeholder.gone(within: 15),
                      "the local placeholder should be matched and removed: \(placeholder.exists ? placeholder.label : "")")
        for label in ["Sending…", "Accepted by agent", "Confirmation pending", "Not seen in chat · check Terminal"] {
            XCTAssertFalse(app.staticTexts[label].exists, "no \"\(label)\" placeholder may be left")
        }
        XCTAssertTrue(sent.firstMatch.exists(within: 5), "the transcript should show the sent message")
        XCTAssertEqual(sent.count, 1, "the message should show once, not twice")
    }

    // MARK: Form asks (omp ≥ 18.18.3, proposal B: the stepper)

    /// `HERDR_MOCK_CHAT_FORM`: herdr-app's question is omp's HTML form (the enyo-ui ask plus
    /// a checkbox field), on a server with `ask_form`.
    private func launchForm(_ environment: [String: String] = [:]) -> XCUIApplication {
        let app = launch("chatview", environment.merging(["HERDR_MOCK_CHAT_FORM": "1"]) { given, _ in given })
        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.otherElements["chat-ask-form"].exists(within: 10),
                      "the form ask should show as the stepper")
        return app
    }

    private func formStep(_ app: XCUIApplication) -> String {
        app.staticTexts["chat-ask-form-step"].firstMatch.label
    }

    private func waitForStep(_ label: String, in app: XCUIApplication, _ message: String = "") {
        XCTAssertTrue(poll(5, every: 0.2) { self.formStep(app) == label },
                      "expected step \(label), got \(formStep(app)). \(message)")
    }

    /// The forward button (Next, Review on the last step, Done from the review) moves on: a
    /// pick never does by itself.
    private func forward(to label: String, in app: XCUIApplication, _ message: String = "") {
        let next = app.buttons["chat-ask-form-next"]
        XCTAssertTrue(next.waitForHittable(timeout: 5), "the forward button should be on screen")
        next.tap()
        waitForStep(label, in: app, message)
    }

    /// Next through every step, keeping each answer, to the review.
    private func forwardToReview(in app: XCUIApplication) {
        for _ in 0..<12 where formStep(app) != "Review" {
            let before = formStep(app)
            app.buttons["chat-ask-form-next"].tap()
            XCTAssertTrue(poll(5, every: 0.2) { self.formStep(app) != before }, "Continue should move on from \(before)")
        }
        waitForStep("Review", in: app)
    }

    /// The review opens at its top; a lower row or Submit may sit below the screen once every
    /// question and answer wraps in full (a drag ends the reveal, so the chat stays put).
    private func scrollInForm(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.exists(within: 5))
        if element.waitForHittable(timeout: 1) { return }
        let card = app.otherElements["chat-ask-form"]
        for _ in 0..<4 where !element.isHittableOnScreen { card.swipeUp(velocity: .slow) }
    }

    /// Step through, change one field, answer another with Other, review (two "Changed"
    /// marks), submit: the card turns into the answered summary carrying both changes, which
    /// the mock server computed from the `agent.answer_form` values it received.
    func testFormStepperChangesAFieldUsesOtherReviewsAndSubmits() {
        let app = launchForm()
        waitForStep("1 of 6", in: app)
        XCTAssertFalse(app.buttons["chat-ask-form-back"].exists, "the first step has nothing to go back to")
        XCTAssertTrue(app.buttons["chat-ask-form-option-0"].isSelected, "omp's recommendation is preselected")
        XCTAssertTrue(app.buttons["chat-ask-form-option-0"].label.contains("Recommended"),
                      "the agent's default is marked: \(app.buttons["chat-ask-form-option-0"].label)")
        attach(app, "form-open")

        // Steps 1–3: keep the recommendation. A tap on a radio picks it and stays; Continue moves on.
        for step in 1...3 {
            app.buttons["chat-ask-form-option-0"].tap()
            XCTAssertEqual(formStep(app), "\(step) of 6", "a pick does not move on by itself")
            forward(to: "\(step + 1) of 6", in: app)
        }
        // Step 4: change it.
        app.buttons["chat-ask-form-option-1"].tap()
        XCTAssertTrue(app.buttons["chat-ask-form-option-1"].isSelected)
        XCTAssertFalse(app.buttons["chat-ask-form-option-0"].isSelected, "a radio holds one answer")
        forward(to: "5 of 6", in: app)
        app.buttons["chat-ask-form-back"].tap()
        waitForStep("4 of 6", in: app, "Back returns to the changed step")
        XCTAssertTrue(app.buttons["chat-ask-form-option-1"].isSelected, "the change is kept")
        attach(app, "form-mid1")
        forward(to: "5 of 6", in: app)

        // Step 5: Something else opens the inline underline text field with the keyboard.
        app.buttons["chat-ask-form-other"].tap()
        let other = app.textViews["chat-ask-form-other-field"].exists
            ? app.textViews["chat-ask-form-other-field"] : app.textFields["chat-ask-form-other-field"]
        XCTAssertTrue(other.exists(within: 5), "Something else opens its inline text field")
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5), "and the keyboard")
        XCTAssertFalse(app.buttons["chat-ask-form-next"].isEnabled, "an empty Something else cannot move on")
        other.typeText("Both: a dashboard row and email to demo@lenscale.ai")
        XCTAssertTrue(app.buttons["chat-ask-form-next"].isEnabled)
        attach(app, "form-mid2")
        other.typeText("\n")
        XCTAssertEqual(formStep(app), "5 of 6", "Return only puts the keyboard away")
        forward(to: "6 of 6", in: app)

        // Step 6: the checkbox group keeps its two recommendations; Review goes to the review.
        XCTAssertTrue(app.buttons["chat-ask-form-option-0"].isSelected)
        XCTAssertTrue(app.buttons["chat-ask-form-option-1"].isSelected)
        XCTAssertFalse(app.buttons["chat-ask-form-option-2"].isSelected)
        app.buttons["chat-ask-form-next"].tap()
        waitForStep("Review", in: app)
        // A review taller than the chat opens at its top, not with its first answers under the header.
        XCTAssertTrue(app.buttons["chat-ask-form-review-0"].waitForHittable(timeout: 3),
                      "the review should open with its first answer on screen")
        let changed = (0..<6).filter { app.buttons["chat-ask-form-review-\($0)"].label.contains("Changed") }
        XCTAssertEqual(changed, [3, 4], "the review marks exactly the two changed answers")
        XCTAssertTrue(app.buttons["chat-ask-form-review-4"].label
            .contains("Both: a dashboard row and email to demo@lenscale.ai"))
        attach(app, "form-review")

        // Tap an answer to change it, then come straight back to the review. With unwrapped
        // questions and answers, the last row and Submit can sit below the fold until scrolled.
        let lastRow = app.buttons["chat-ask-form-review-5"]
        scrollInForm(lastRow, in: app)
        XCTAssertTrue(lastRow.waitForHittable(timeout: 5))
        lastRow.tap()
        waitForStep("6 of 6", in: app)
        app.buttons["chat-ask-form-next"].tap()
        waitForStep("Review", in: app, "an answer edited from the review returns to it")

        let submit = app.buttons["chat-ask-form-submit"]
        scrollInForm(submit, in: app)
        submit.tap()
        let answered = app.descendants(matching: .any)["chat-ask-form-answered"]
        XCTAssertTrue(answered.exists(within: 10), "Submit shows the answered summary")
        XCTAssertTrue(answered.label.contains("You answered 6 of 6"), answered.label)
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-form-answer-3"].label
            .contains("I'll pick first; the build waits"), "the changed field reached the server")
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-form-answer-4"].label
            .contains("Both: a dashboard row and email to demo@lenscale.ai"), "Other's text reached the server")
        XCTAssertFalse(app.buttons["chat-ask-form-submit"].exists, "an answered form offers no stepper")
        answered.waitForSettledFrame()
        attach(app, "form-done")
    }

    /// The selections and the step survive the chat being torn down (the Terminal and back).
    func testFormSelectionsSurviveLeavingTheChat() {
        let app = launchForm()
        app.buttons["chat-ask-form-option-1"].tap()
        forward(to: "2 of 6", in: app)
        app.buttons["chat-switch-terminal"].tap()
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected)
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.gone(within: 6), "Terminal tears the chat down")
        app.buttons["chat-switch-chat"].tap()
        XCTAssertTrue(app.otherElements["chat-ask-form"].exists(within: 8))
        waitForStep("2 of 6", in: app, "the step is kept")
        app.buttons["chat-ask-form-back"].tap()
        waitForStep("1 of 6", in: app)
        XCTAssertTrue(app.buttons["chat-ask-form-option-1"].isSelected, "the change is kept")
    }

    /// herdr cannot drive the terminal form any more (someone is answering it there): the
    /// card offers the Terminal.
    func testFormMovedInTheTerminalOffersTheTerminal() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_ANSWER": "ask_form_moved"])
        forwardToReview(in: app)
        let submit = app.buttons["chat-ask-form-submit"]
        scrollInForm(submit, in: app)
        submit.tap()
        let terminal = app.buttons["chat-ask-terminal"]
        XCTAssertTrue(terminal.exists(within: 8), "ask_form_moved offers Answer in Terminal")
        terminal.tap()
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected)
    }

    /// herdr refuses a value: the card goes to that field's step and says why.
    func testFormInvalidShowsTheErrorOnItsStep() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_ANSWER": "ask_form_invalid"])
        forwardToReview(in: app)
        let submit = app.buttons["chat-ask-form-submit"]
        scrollInForm(submit, in: app)
        submit.tap()
        let error = app.staticTexts["chat-ask-form-error"]
        XCTAssertTrue(error.exists(within: 8), "the refused field shows herdr's reason")
        XCTAssertEqual(formStep(app), "5 of 6", "on the refused field's step")
    }

    /// herdr's Markdown context: the comparison table draws as a table inside the card (not
    /// the plain text's " · " rows), on the first step only.
    func testFormContextTableDrawsAsATable() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_CONTEXT": "table"])
        let card = app.descendants(matching: .any)["chat-ask-form"]
        let table = card.descendants(matching: .any)["chat-markdown-table"]
        XCTAssertTrue(table.exists(within: 8), "the context's table is a table in the card")
        XCTAssertTrue(table.staticTexts["Sales / acquisitions"].exists, "the header cell is its own text")
        XCTAssertFalse(card.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "five choices")).firstMatch.exists,
                       "the Markdown replaces the plain intro")
        attach(app, "form-context-table")
        // Step 1 is a radio: a pick stays on the step; Continue moves on.
        // The table makes the step tall, so its options can start below the screen.
        let keep = app.buttons["chat-ask-form-option-0"]
        for _ in 0..<4 where !keep.isHittableOnScreen { card.swipeUp(velocity: .slow) }
        XCTAssertTrue(keep.isHittableOnScreen, "the first step's options should come on screen")
        keep.tap()
        forward(to: "2 of 6", in: app)
        XCTAssertFalse(table.exists, "the context belongs to the first step")
    }

    /// A server without `ask_form`: the steps read-only, and Answer in Terminal.
    func testFormOnAServerWithoutTheCapabilityIsReadOnly() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_CAPABILITY": "0"])
        let terminal = app.buttons["chat-ask-terminal"]
        XCTAssertTrue(terminal.exists(within: 8), "an older server answers in the Terminal")
        XCTAssertFalse(app.buttons["chat-ask-form-option-0"].isEnabled, "the options are read-only")
        XCTAssertFalse(app.buttons["chat-ask-form-submit"].exists)
        attach(app, "form-no-capability")
        app.buttons["chat-ask-form-next"].tap()
        waitForStep("2 of 6", in: app, "the steps can still be read")
        terminal.tap()
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected, "Answer in Terminal switches to it")
    }

    /// A read-only form (here a server without `ask_form`) steps through every field: the
    /// textarea last with omp's prefilled value, Answer in Terminal on each step, and no
    /// review or Submit.
    func testReadOnlyFormStepsToItsTextareaAndTheTerminal() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_TEXTAREA": "1", "HERDR_MOCK_CHAT_FORM_CAPABILITY": "0"])
        let terminal = app.buttons["chat-ask-terminal"]
        XCTAssertTrue(terminal.exists(within: 8), "a read-only form answers in the Terminal")
        XCTAssertEqual(formStep(app), "1 of 7")
        XCTAssertFalse(app.buttons["chat-ask-form-option-0"].isEnabled, "the options are read-only")
        for step in 2...7 {
            app.buttons["chat-ask-form-next"].tap()
            waitForStep("\(step) of 7", in: app, "the read-only form steps through every field")
            XCTAssertTrue(terminal.exists, "Answer in Terminal on step \(step)")
            XCTAssertFalse(app.buttons["chat-ask-form-submit"].exists, "no Submit on a read-only form")
        }
        XCTAssertEqual(app.staticTexts["chat-ask-form-title"].firstMatch.label, "Anything else for the build")
        let value = app.staticTexts["chat-ask-form-text"].firstMatch
        XCTAssertTrue(value.exists(within: 5), "the textarea shows read-only")
        XCTAssertTrue(value.label.contains("Keep the 1 Nov palette.") && value.label.contains("No stock photos"),
                      "the textarea shows omp's prefilled value: \(value.label)")
        XCTAssertFalse(app.buttons["chat-ask-form-next"].isEnabled, "the last field has no Next")
        value.waitForSettledFrame()
        attach(app, "form-textarea")
        terminal.tap()
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected, "Answer in Terminal switches to it")
    }

    /// herdr (#394) types a textarea answer only while it fits omp's editor: a longer one is
    /// refused on its step, which then offers the Terminal.
    func testTextareaTooLongForTheAppOffersTheTerminal() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_TEXTAREA": "1"])
        forwardToReview(in: app)
        let notesRow = app.buttons["chat-ask-form-review-6"]
        XCTAssertTrue(notesRow.exists(within: 5), "the review lists the textarea")
        XCTAssertTrue(notesRow.label.contains("Keep the 1 Nov palette."), "the review shows the prefill: \(notesRow.label)")
        scrollInForm(notesRow, in: app)
        notesRow.tap()
        waitForStep("7 of 7", in: app)
        let text = app.textViews["chat-ask-form-text"].exists ? app.textViews["chat-ask-form-text"]
            : app.textFields["chat-ask-form-text"]
        XCTAssertTrue(text.exists(within: 5), "an answerable textarea is editable")
        XCTAssertTrue((text.value as? String ?? "").contains("No stock photos"), "the editor holds the prefill")
        text.tap()
        text.typeText("\nNo new fonts either.")
        app.buttons["chat-ask-form-next"].tap()
        waitForStep("Review", in: app, "the edited textarea returns to the review")
        let submit = app.buttons["chat-ask-form-submit"]
        scrollInForm(submit, in: app)
        submit.tap()
        let error = app.staticTexts["chat-ask-form-error"]
        XCTAssertTrue(error.exists(within: 8), "the refused textarea shows herdr's reason")
        XCTAssertTrue(error.label.contains("answer in the terminal"), error.label)
        XCTAssertEqual(formStep(app), "7 of 7", "the refusal opens the textarea's step")
        XCTAssertTrue(app.buttons["chat-ask-terminal"].exists(within: 5),
                      "a value only the Terminal can enter offers it")
        error.waitForSettledFrame()
        attach(app, "form-textarea-too-long")
    }

    /// A form that timed out reads as one compact line.
    func testTimedOutFormIsACompactLine() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_FORM": "1", "HERDR_MOCK_CHAT_FORM_STATUS": "timed_out"], still: false)
        openAgent("herdr-app", in: app)
        let ended = app.staticTexts["chat-ask-form-ended"]
        XCTAssertTrue(ended.exists(within: 10))
        XCTAssertEqual(ended.label, "Timed out · recommendations used")
        XCTAssertFalse(app.buttons["chat-ask-form-option-0"].exists)
        attach(app, "form-timed-out")
    }

    /// Dismiss on a pending form: the card turns into the compact Cancelled line.
    func testDismissingAFormReadsCancelled() {
        let app = launchForm(["HERDR_MOCK_CHAT_DISMISS": "1"])
        let dismiss = app.buttons["chat.ask.dismiss"]
        XCTAssertTrue(dismiss.exists(within: 5), "a dismissable form offers Dismiss next to Back")
        dismiss.tap()
        let ended = app.staticTexts["chat-ask-form-ended"]
        XCTAssertTrue(ended.exists(within: 8))
        XCTAssertEqual(ended.label, "Cancelled")
    }

    /// A guest whose host marks the form dismissable dismisses it the same way.
    func testGuestDismissesAForm() {
        let app = launch("guestchat", ["HERDR_MOCK_CHAT_FORM": "1", "HERDR_MOCK_CHAT_DISMISS": "1"])
        let dismiss = app.buttons["chat.ask.dismiss"]
        XCTAssertTrue(dismiss.exists(within: 12))
        dismiss.tap()
        let ended = app.staticTexts["chat-ask-form-ended"]
        XCTAssertTrue(ended.exists(within: 8))
        XCTAssertEqual(ended.label, "Cancelled")
    }

    /// A form the chat cannot fill (no `ask_form`) still offers Dismiss; a refused dismiss
    /// shows its reason on the card, not nowhere (herdrup#782).
    func testDismissRefusedOnAReadOnlyFormShowsTheError() {
        let app = launchForm(["HERDR_MOCK_CHAT_FORM_CAPABILITY": "0", "HERDR_MOCK_CHAT_DISMISS": "1",
                              "HERDR_MOCK_CHAT_DISMISS_ANSWER": "forbidden"])
        let dismiss = app.buttons["chat.ask.dismiss"]
        XCTAssertTrue(dismiss.exists(within: 5), "a read-only form still offers Dismiss")
        dismiss.tap()
        let problem = app.staticTexts["chat-ask-problem"]
        XCTAssertTrue(problem.exists(within: 8), "the refusal shows on the card")
        XCTAssertEqual(problem.label, "Couldn't dismiss: mock refusal")
        XCTAssertEqual(app.buttons.matching(identifier: "chat-ask-terminal").count, 1,
                       "one Answer in Terminal, not a second from the problem")
    }

    /// The same for a guest whose form needs the Terminal.
    func testGuestDismissRefusedOnANeedsTerminalFormShowsTheError() {
        let app = launch("guestchat", ["HERDR_MOCK_CHAT_FORM": "3", "HERDR_MOCK_CHAT_FORM_CAPABILITY": "0",
                                       "HERDR_MOCK_CHAT_DISMISS": "1", "HERDR_MOCK_CHAT_DISMISS_ANSWER": "forbidden"])
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-needs-terminal"].exists(within: 12))
        let dismiss = app.buttons["chat.ask.dismiss"]
        XCTAssertTrue(dismiss.exists(within: 5))
        dismiss.tap()
        let problem = app.staticTexts["chat-ask-problem"]
        XCTAssertTrue(problem.exists(within: 8), "the refusal shows on the card")
        XCTAssertEqual(problem.label, "Couldn't dismiss: mock refusal")
    }

    // MARK: - Guest

    /// A shared omp agent on a host serving guests its transcript: the Chat tab, first;
    /// no note cards; and the guest answers omp's question with the owner's buttons
    /// (`agent.answer` on the shared agent), with no "waiting for the owner" footer.
    func testGuestChatTabAnswersTheQuestion() {
        let app = launch("guestchat")
        let tab = app.buttons["guest-tab-chat"]
        XCTAssertTrue(tab.exists(within: 12), "the guest should get a Chat tab")
        XCTAssertTrue(tab.isSelected, "Chat should be the guest's first tab")
        XCTAssertTrue(app.buttons["guest-tab-terminal"].exists)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 8))
        let option = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(option.exists(within: 8), "a guest answers with the owner's buttons")
        XCTAssertFalse(app.descendants(matching: .any)["chat-ask-waiting"].exists,
                       "an answerable question does not wait for the owner")
        for id in ["chat-note", "chat-agent-group", "chat-agent-messages", "chat-quiet", "chat-job"] {
            XCTAssertFalse(app.descendants(matching: .any)[id].exists, "guests see no \(id)")
        }
        attach(app, "chat-guest")

        app.buttons["guest-tab-terminal"].tap()
        XCTAssertTrue(chat.gone(within: 6))
        tab.tap()
        XCTAssertTrue(chat.exists(within: 6))

        app.buttons["chat-ask-option-0"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-chosen"].exists(within: 8),
                      "the answered question shows the choice")
        let hostCalls = app.descendants(matching: .any)["guest-host-calls"]
        XCTAssertTrue(poll(6, every: 0.3) { hostCalls.label.contains("agent.answer:Yes, post them") },
                      "the answer reaches the host as agent.answer: \(hostCalls.label)")
        let refused = app.descendants(matching: .any)["guest-forbidden-calls"].label
        XCTAssertFalse(refused.contains("agent.transcript"), "the transcript is on the guest allowlist: \(refused)")
        XCTAssertFalse(refused.contains("agent.answer"), "a guest's answer is allowed: \(refused)")
    }

    /// A host older than guest answers withholds `answerable` from the guest: the question
    /// shows read-only, waiting for the owner, as before.
    func testGuestChatWaitsForTheOwnerOnAnOlderHost() {
        let app = launch("guestchat", ["HERDR_MOCK_GUEST_OWNER_ANSWERS": "1"])
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 12))
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-waiting"].exists(within: 8),
                      "the guest sees the question waiting for the owner")
        XCTAssertFalse(app.buttons["chat-ask-option-0"].exists, "this host keeps answers for the owner")
        attach(app, "chat-guest-owner-answers")
    }

    /// A guest answers a three-question omp form (herdrup#714, herdr#455) in the chat: one
    /// step per question, then Submit sends every answer at once with `agent.answer_form`.
    func testGuestAnswersAThreeQuestionForm() {
        let app = launch("guestchat", ["HERDR_MOCK_CHAT_FORM": "3"])
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-form"].exists(within: 12))
        waitForStep("1 of 3", in: app, "a guest answers the form one question at a time")
        XCTAssertFalse(app.descendants(matching: .any)["chat-ask-waiting"].exists,
                       "a host that lets guests answer never says the owner will")
        XCTAssertFalse(app.descendants(matching: .any)["chat-ask-needs-terminal"].exists)
        attach(app, "form-guest-three")
        app.buttons["chat-ask-form-option-1"].tap()
        forward(to: "2 of 3", in: app)
        app.buttons["chat-ask-form-option-1"].tap()
        forward(to: "3 of 3", in: app)
        app.buttons["chat-ask-form-option-0"].tap()
        app.buttons["chat-ask-form-next"].tap()
        waitForStep("Review", in: app)
        let hostCalls = app.descendants(matching: .any)["guest-host-calls"]
        XCTAssertFalse(hostCalls.label.contains("agent.answer_form"), "nothing is sent before Submit")
        app.buttons["chat-ask-form-submit"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-form-answered"].exists(within: 8),
                      "the answered form shows its answers")
        XCTAssertTrue(poll(6, every: 0.3) {
            hostCalls.label.components(separatedBy: ";").filter { $0.hasPrefix("agent.answer_form:") }
                == [#"agent.answer_form:["auto_reject", "moratorium"]"#]
        }, "one agent.answer_form carries the two changed answers: \(hostCalls.label)")
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-form-answer-1"].label
            .contains("Every regional law"))
        XCTAssertFalse(app.descendants(matching: .any)["guest-forbidden-calls"].label.contains("agent.answer_form"))
    }

    /// A host whose guest ping leaves out `ask_form` (herdr before #455): the guest cannot
    /// answer the form in the chat, and nothing says the owner will. The card sends the
    /// guest to the Terminal, where the menu keys are (herdrup#714).
    func testGuestFormTheChatCannotAnswerNeedsTheTerminal() {
        let app = launch("guestchat", ["HERDR_MOCK_CHAT_FORM": "3", "HERDR_MOCK_CHAT_FORM_CAPABILITY": "0"])
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-form"].exists(within: 12))
        let needsTerminal = app.descendants(matching: .any)["chat-ask-needs-terminal"]
        XCTAssertTrue(needsTerminal.exists(within: 8), "the card says the Terminal answers")
        XCTAssertEqual(needsTerminal.label, "This question needs the Terminal")
        XCTAssertFalse(app.descendants(matching: .any)["chat-ask-waiting"].exists,
                       "no 'waiting for the owner' without the host saying so")
        XCTAssertFalse(app.buttons["chat-ask-form-option-0"].isEnabled, "the chat cannot answer it")
        attach(app, "form-guest-needs-terminal")
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        app.buttons["chat-ask-terminal"].tap()
        XCTAssertTrue(chat.gone(within: 6), "the button opens the Terminal, where the menu keys are")
        XCTAssertTrue(app.buttons["guest-tab-terminal"].isSelected)
        XCTAssertFalse(app.staticTexts["NEEDS JERRY"].exists)
    }

    /// A host that keeps answers for the owner refuses the guest's `agent.answer_form`
    /// (`guest_forbidden`): that explicit refusal, and only it, leaves the form waiting for
    /// the owner.
    func testGuestFormWaitsForTheOwnerOnceTheHostRefusesTheAnswer() {
        let app = launch("guestchat", ["HERDR_MOCK_CHAT_FORM": "1", "HERDR_MOCK_GUEST_OWNER_ANSWERS": "1"])
        XCTAssertTrue(app.otherElements["chat-ask-form"].exists(within: 12))
        let waiting = app.descendants(matching: .any)["chat-ask-waiting"]
        XCTAssertFalse(waiting.exists, "nothing is known yet about who answers")
        forwardToReview(in: app)
        let submit = app.buttons["chat-ask-form-submit"]
        scrollInForm(submit, in: app)
        submit.tap()
        XCTAssertTrue(waiting.exists(within: 8), "the refused guest sees the form waiting for the owner")
        XCTAssertTrue(waiting.label.contains("WAITING FOR JERRY TO ANSWER"), waiting.label)
        XCTAssertFalse(app.buttons["chat-ask-form-submit"].exists)
        XCTAssertFalse(app.buttons["chat-ask-terminal"].exists, "a guest has no Terminal to answer in")
        attach(app, "form-guest")
    }

    /// A paused share (its agent not in the pane's foreground) still has its conversation in
    /// omp's session file: the Chat tab, the guest's first, loads it instead of spinning.
    func testGuestChatLoadsWhilePaused() {
        let app = launch("guestpaused", ["HERDR_MOCK_GUEST_CHAT": "1"])
        let tab = app.buttons["guest-tab-chat"]
        XCTAssertTrue(tab.exists(within: 12), "a paused omp share keeps its Chat tab")
        XCTAssertTrue(tab.isSelected, "Chat should be the guest's first tab")
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 8))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 },
                      "a paused agent's chat should load its turns (turns=\(turns(chat)))")
        XCTAssertFalse(app.descendants(matching: .any)["chat-loading"].exists, "no endless spinner")
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask"].exists(within: 8),
                      "the conversation's question shows")
        XCTAssertFalse(app.descendants(matching: .any)["chat-ask-waiting"].exists,
                       "an answerable question does not wait for the owner")
        attach(app, "chat-guest-paused")
    }

    /// A host that predates guest transcripts: no Chat tab, the terminal as before.
    func testGuestHasNoChatTabOnAnOlderHost() {
        let app = launch("guestpane")
        XCTAssertTrue(app.otherElements["guest-terminal"].exists(within: 12))
        XCTAssertFalse(app.buttons["guest-tab-chat"].exists, "no capability, no Chat tab")
        XCTAssertFalse(app.descendants(matching: .any)["chat-view"].firstMatch.exists)
    }

    // MARK: Prompt history (#1242)

    private static let promptRow = NSPredicate(format: "identifier BEGINSWITH %@", "agent-prompt-history-row-")

    /// Opens herdr-app in Chat, waits for its newest page, runs `beforeOpening` on the landed
    /// chat, then opens the right toolbar's Prompts tab.
    private func openChatToolsPrompts(_ environment: [String: String] = [:],
                                      beforeOpening: (XCUIApplication, XCUIElement) -> Void = { _, _ in })
        -> (XCUIApplication, XCUIElement) {
        let app = launch("chatview", environment)
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "an omp agent should open in Chat")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        beforeOpening(app, chat)
        let toggle = app.buttons["chat-tools-toggle"].firstMatch
        XCTAssertTrue(toggle.exists(within: 6), "Chat should offer the right tools toggle")
        toggle.tap()
        let panel = app.descendants(matching: .any)["chat-tools-panel"].firstMatch
        XCTAssertTrue(panel.exists(within: 6), "the side panel should open")
        let promptsTab = app.buttons["side-panel-tab-tool:prompts"].firstMatch
        if promptsTab.exists {
            promptsTab.tap()
        } else {
            let promptsRow = app.buttons["side-panel-open-prompts"].firstMatch
            if !promptsRow.exists(within: 3) {
                app.buttons["side-panel-plus"].firstMatch.tap()
            }
            XCTAssertTrue(promptsRow.exists(within: 6), "the side panel start page should offer Your messages")
            promptsRow.tap()
        }
        return (app, panel)
    }

    /// With Chat available the right toolbar's Prompts rows are buttons, and picking one jumps
    /// there in Chat: question 38 (the fifth newest prompt, below the two mockup turns and
    /// questions 40 and 39) is above the viewport once Chat lands at the bottom, and picking its
    /// row brings it in.
    func testPromptHistoryRowsAreSelectableWhileChatIsAvailable() {
        let text = "Synthetic question 38: is check 38 green?"
        var chat: XCUIElement!
        var target: XCUIElement!
        // On screen: in the chat, below the foot of the pane's floating header (#1114), which rows
        // scroll under (as in testUpArrowJumpsToMyPreviousMessageAcrossAnOlderPage).
        func onScreen(_ app: XCUIApplication) -> Bool {
            let edge = app.descendants(matching: .any)["pane-header-edge"].firstMatch
            let top = edge.exists ? max(chat.frame.minY, edge.frame.maxY) : chat.frame.minY
            return target.exists && !target.frame.isEmpty
                && chat.frame.contains(CGPoint(x: target.frame.midX, y: target.frame.minY + 1))
                && target.frame.minY >= top - 1
        }
        let (app, _) = openChatToolsPrompts { app, landedChat in
            chat = landedChat
            target = app.staticTexts[text].firstMatch
            // Chat lands on the newest turn; the history opens only once it has.
            XCTAssertTrue(app.buttons["chat-jump-latest"].firstMatch.waitForNotHittable(timeout: 8),
                          "Chat should land at the newest turn")
            XCTAssertFalse(onScreen(app), "question 38 starts above the viewport, so only a jump can bring it in")
        }
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
        XCTAssertTrue(row.waitForHittable(timeout: 8), "question 38 should list as a selectable row")
        row.waitForSettledFrame()
        attach(app, "prompt-history-selectable")

        row.tap()
        let close = app.buttons["chat-tools-close"].firstMatch
        if close.isHittableOnScreen { close.tap() }
        XCTAssertTrue(chat.exists(within: 6), "and lands in Chat")
        XCTAssertTrue(poll(8, every: 0.3) { onScreen(app) },
                      "picking question 38 jumps Chat to it (frame \(target.frame), chat \(chat.frame))")
        attach(app, "prompt-history-jumped")
    }

    // MARK: Read once seen (#1131)

    /// `HERDR_MOCK_PROMPT_LOG=1`: herdr logs question 37 to herdr-app, finished and unread, its
    /// reply preview that turn's reply. A reply row lying wholly under the pane's floating header
    /// (#1114) is in the scroll view's bounds but not seen: after the dwell it is still unread.
    /// Scrolled below the header's foot it is seen, and the app marks it read on its own. The
    /// probe (`chat-mock-prompt-log-marked`) lists what herdr was asked to mark, and
    /// `chat-mock-prompt-log-reply-frame` reports the reply row's global vertical span from plain
    /// SwiftUI geometry (independent of the seen/cover logic under test).
    func testAReplyUnderTheHeaderIsNotReadUntilItScrollsIntoView() {
        let probe = { (app: XCUIApplication) in
            app.descendants(matching: .any)["chat-mock-prompt-log-marked"].firstMatch
        }
        let (app, _) = openChatToolsPrompts(["HERDR_MOCK_PROMPT_LOG": "1"]) { app, _ in
            XCTAssertTrue(app.buttons["chat-jump-latest"].firstMatch.waitForNotHittable(timeout: 8),
                          "Chat should land at the newest turn")
            XCTAssertEqual(probe(app).label, "none", "precondition: question 37's reply is above the viewport, unread")
        }
        // Question 30 first, so the rows above question 38 are drawn and the long drag below does
        // not end at their top. Then question 38 jumps to the top of the chat, below the header:
        // question 37's reply, just above it, is under the header or above the screen.
        pickPrompt(30, in: app)
        pickPrompt(38, in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 6))
        let question = app.staticTexts["Synthetic question 38: is check 38 green?"].firstMatch
        XCTAssertTrue(poll(8, every: 0.3) { question.exists && question.isHittableOnScreen }, "Chat jumped to question 38")
        question.waitForSettledFrame()

        let edge = app.descendants(matching: .any)["pane-header-edge"].firstMatch
        let headerTopProbe = app.descendants(matching: .any)["find-step-probe"].firstMatch
        let replyFrameProbe = app.descendants(matching: .any)["chat-mock-prompt-log-reply-frame"].firstMatch
        XCTAssertTrue(edge.exists, "the pane's floating header")
        XCTAssertTrue(replyFrameProbe.exists(within: 4), "the reply's geometry probe")
        func replySpan() -> (minY: CGFloat, maxY: CGFloat)? {
            let parts = replyFrameProbe.label.split(separator: ",")
            guard parts.count == 2,
                  let minY = Double(parts[0]),
                  let maxY = Double(parts[1]),
                  maxY > minY else { return nil }
            return (CGFloat(minY), CGFloat(maxY))
        }
        func waitForSettledReplySpan() {
            var previous = replySpan()
            for _ in 0..<8 {
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                let current = replySpan()
                if let previous, let current,
                   abs(current.minY - previous.minY) < 0.5,
                   abs(current.maxY - previous.maxY) < 0.5 { return }
                previous = current
            }
        }
        // The whole reply row clears the header's foot by a small margin while staying below the
        // header's top (wholly under the floating header, not above the screen).
        let margin: CGFloat = 4
        func underHeader() -> Bool {
            guard let span = replySpan() else { return false }
            let top = headerTopProbe.exists ? headerTopProbe.frame.minY : chat.frame.minY
            return span.minY >= top - 0.5 && span.maxY <= edge.frame.maxY - margin
        }
        // A slow drag held before it lifts moves the rows by about its length, with no fling.
        func dragRows(down dy: CGFloat) {
            let top = max(chat.frame.minY, edge.frame.maxY)
            let start = chat.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: chat.frame.width / 2, dy: (top + chat.frame.maxY) / 2 - chat.frame.minY))
            start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        _ = poll(4, every: 0.2) { replySpan() != nil }
        // Bring the reply down from above in short steps, never past the header's foot.
        for _ in 0..<10 where !underHeader() {
            // A lazy row just drawn first reports a place far below the screen. Wait for the real
            // one; if it does not come by itself, a short drag makes the row report again.
            func misplaced() -> Bool { replySpan().map { $0.minY > chat.frame.maxY } ?? false }
            if misplaced(), !poll(1.5, every: 0.1, { !misplaced() }) {
                dragRows(down: 4)
            } else if let span = replySpan() {
                if span.maxY > edge.frame.maxY - margin { break }
                dragRows(down: max(4, (edge.frame.maxY - margin - 4 - span.maxY) * 0.8))
            } else {
                dragRows(down: 16)
            }
            waitForSettledReplySpan()
        }
        let headerTop = headerTopProbe.exists ? headerTopProbe.frame.minY : chat.frame.minY
        XCTAssertTrue(underHeader(),
                      "precondition: question 37's reply lies wholly under the header (reply \(replyFrameProbe.label), top \(headerTop), foot \(edge.frame))")
        attach(app, "chat-reply-under-header")
        XCTAssertFalse(poll(2.5, every: 0.25) { probe(app).label != "none" },
                       "a reply under the header is not seen: nothing is marked after the dwell (\(probe(app).label))")
        XCTAssertTrue(underHeader(),
                      "and it stayed under the header throughout (reply \(replyFrameProbe.label), top \(headerTop), foot \(edge.frame))")

        // Behind the status line's open board it is not seen either (#1701). One quick drag takes it
        // there: it must not rest in the open part of the chat for the dwell.
        let status = app.buttons["chat-status-line"].firstMatch
        XCTAssertTrue(status.waitForHittable(timeout: 5), "the chat's status line")
        status.tap()
        let board = app.descendants(matching: .any)["chat-status-board"].firstMatch
        XCTAssertTrue(board.exists(within: 5), "the status line opens its board")
        board.waitForSettledFrame()
        guard let beforeDrag = replySpan() else {
            XCTFail("reply geometry missing before scroll (\(replyFrameProbe.label))")
            return
        }
        let from = chat.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: chat.frame.width / 2, dy: edge.frame.maxY - chat.frame.minY + 24))
        from.press(forDuration: 0.05,
                   thenDragTo: from.withOffset(CGVector(dx: 0, dy: board.frame.minY - beforeDrag.minY + 30)),
                   withVelocity: XCUIGestureVelocity(rawValue: 5000), thenHoldForDuration: 0.3)
        waitForSettledReplySpan()
        // `.fast` (750 points a second) kept it in the open part for longer than the 0.5 s dwell.
        XCTAssertEqual(probe(app).label, "none", "precondition: the drag crossed the open part within the dwell")
        func behindBoard() -> Bool {
            replySpan().map { $0.minY >= board.frame.minY && $0.maxY <= status.frame.maxY } ?? false
        }
        // The chat can keep the quick drag's speed and carry the reply questions past the board. From
        // below it comes back up behind the board without crossing the open part.
        for _ in 0..<16 where !behindBoard() {
            guard let span = replySpan(), span.maxY > status.frame.maxY else { break }
            let up = (span.minY + span.maxY - board.frame.minY - status.frame.maxY) / 2
            dragRows(down: -max(4, min(up, chat.frame.height * 0.4)))
            waitForSettledReplySpan()
        }
        XCTAssertTrue(behindBoard(), "precondition: the reply lies behind the board (reply \(replyFrameProbe.label), board \(board.frame))")
        attach(app, "chat-reply-behind-board")
        XCTAssertFalse(poll(2.5, every: 0.25) { probe(app).label != "none" },
                       "a reply behind the board is not seen: nothing is marked after the dwell (\(probe(app).label))")
        XCTAssertTrue(behindBoard(), "and it stayed behind the board throughout (reply \(replyFrameProbe.label))")

        // With the board closed it shows, and once it has held for the dwell it is read.
        status.tap()
        XCTAssertTrue(board.gone(within: 5), "the status line closes the board")
        XCTAssertTrue(replySpan().map { $0.minY >= edge.frame.maxY && $0.minY < status.frame.minY } ?? false,
                      "the reply is in view (reply \(replyFrameProbe.label), foot \(edge.frame), line \(status.frame))")
        XCTAssertTrue(poll(6, every: 0.25) { probe(app).label == "pl-q37" },
                      "a reply in view is marked read on its own (\(probe(app).label))")
        attach(app, "chat-reply-in-view-read")
    }

    /// A jump draws only a few rows above its question, so a small drag down draws the next block.
    /// The chat moves with the finger and no further: the block used to be drawn twice, and the
    /// chat stood ten questions further up.
    func testASmallDragAfterAJumpKeepsTheQuestionInView() {
        let (app, _) = openChatToolsPrompts()
        pickPrompt(38, in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        let question = app.staticTexts["Synthetic question 38: is check 38 green?"].firstMatch
        XCTAssertTrue(poll(8, every: 0.3) { question.exists && question.isHittableOnScreen }, "Chat jumped to question 38")
        question.waitForSettledFrame()
        let before = question.frame.minY
        let start = chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 160)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(question.exists, "question 38 is still drawn")
        question.waitForSettledFrame()
        attach(app, "chat-drag-after-jump")
        XCTAssertEqual(question.frame.minY - before, 160, accuracy: 60, "the chat moved with the finger")
    }

    /// Picks question `number` in the Prompts tab, opening the panel again if it closed, and
    /// closes the panel where it covers the chat.
    private func pickPrompt(_ number: Int, in app: XCUIApplication) {
        let panel = app.descendants(matching: .any)["chat-tools-panel"].firstMatch
        if !panel.exists {
            app.buttons["chat-tools-toggle"].firstMatch.tap()
            XCTAssertTrue(panel.exists(within: 6), "the side panel should open")
            let tab = app.buttons["side-panel-tab-tool:prompts"].firstMatch
            if tab.exists(within: 3) { tab.tap() }
        }
        let row = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@", "Synthetic question \(number): is check \(number) green?")).firstMatch
        for _ in 0..<6 where !row.waitForHittable(timeout: 3) { panel.swipeUp() }
        XCTAssertTrue(row.isHittableOnScreen, "question \(number) should list as a selectable row")
        row.tap()
        let close = app.buttons["chat-tools-close"].firstMatch
        if close.isHittableOnScreen {
            close.tap()
            XCTAssertTrue(panel.gone(within: 5), "the side panel should close")
        }
    }

    /// `HERDR_MOCK_CHAT_REFUSE_AFTER=1`: the first page loads, then the agent refuses its
    /// transcript (recoverable). With Chat withheld, the right toolbar is not reachable, so
    /// the More menu offers Agent prompt history which keeps its cached prompts read-only under
    /// a banner with Retry; nothing renders as selectable while Chat is withheld.
    func testPromptHistoryKeepsCachedPromptsReadOnlyWhileChatRecovers() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_REFUSE_AFTER": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "an omp agent should open in Chat")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        // Trigger the second transcript fetch so the mock returns recoverable refusal.
        let refresh = app.buttons["terminal-refresh"].firstMatch
        XCTAssertTrue(refresh.exists(within: 6))
        refresh.tap()
        XCTAssertTrue(app.buttons["chat-tools-toggle"].firstMatch.gone(within: 10),
                      "recoverable refusal withholds Chat and the right toolbar")

        let more = app.buttons["terminal-actions"].firstMatch
        XCTAssertTrue(more.exists(within: 6))
        more.tap()
        let fallback = app.buttons["Agent prompt history"].firstMatch
        XCTAssertTrue(fallback.exists(within: 6),
                      "More menu should offer Agent prompt history when the right toolbar is unreachable")
        fallback.tap()

        let sheet = app.descendants(matching: .any)["agent-prompt-history-sheet"].firstMatch
        XCTAssertTrue(sheet.exists(within: 6), "the per-agent prompt history sheet should open")
        let banner = app.descendants(matching: .any)["agent-prompt-history-unavailable-banner"].firstMatch
        XCTAssertTrue(banner.exists(within: 10), "the refusal should show in the history")
        XCTAssertTrue(app.buttons["agent-prompt-history-retry"].exists(within: 4), "a recoverable refusal offers Retry")
        let cached = app.descendants(matching: .any).matching(Self.promptRow)
        XCTAssertTrue(cached.firstMatch.exists(within: 4), "the cached prompts stay listed")
        XCTAssertEqual(app.buttons.matching(Self.promptRow).count, 0,
                       "no row renders as selectable while Chat is withheld")
        banner.waitForSettledFrame()
        attach(app, "prompt-history-recovering")

        cached.firstMatch.tap()
        XCTAssertTrue(sheet.exists, "a read-only row does not jump or close the history")
    }

    /// `HERDR_MOCK_CHAT_COMPACTING=3` with `HERDR_MOCK_CHAT_ANSWERED`: the agent is idle, yet
    /// `chat-compacting` shows "Compacting context…" while `compacting` is set, then clears and
    /// shows `chat-compacted` with `"Context compacted · 163k → 35k"` once the summary lands.
    func testCompactingShowsWorkingRowThenCompactedDivider() {
        let app = launch("chatview", [
            "HERDR_MOCK_CHAT_COMPACTING": "3",
            "HERDR_MOCK_CHAT_ANSWERED": "Yes, merge and deploy",
        ])
        let agent = app.staticTexts["herdr-app"].firstMatch
        if !agent.exists {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            if idle.exists(within: 5) { idle.tapToExpand() }
        }
        XCTAssertTrue(agent.exists(within: 12), "the home should list herdr-app")
        agent.tap()
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))

        let compacting = app.descendants(matching: .any)["chat-compacting"].firstMatch
        XCTAssertTrue(compacting.exists(within: 8), "compacting row should show even when agent is idle")
        XCTAssertTrue(compacting.label.contains("Compacting context…"),
                      "expected Compacting context… label, got \(compacting.label)")

        let compacted = app.descendants(matching: .any)["chat-compacted"].firstMatch
        XCTAssertTrue(compacted.exists(within: 12), "compacted divider should appear after compaction ends")
        XCTAssertTrue(compacted.label.contains("Context compacted · 163k → 35k"),
                      "expected token summary text, got \(compacted.label)")
        XCTAssertTrue(compacting.gone(within: 4), "compacting row should clear once summary arrives")
    }

    // MARK: - 7B Sent Attachments & 8B Gitmoot Notes

    /// 7B: right-aligned single row capped at 3 slots + "+N files" tile. Tapping "+N" expands
    /// into a wrapped grid (collapsible again); tapping an image opens the 1C image viewer at
    /// that image with all of that prompt's images in the filmstrip.
    func testSentAttachmentsStripExpandsAndOpensImageViewerAtTappedImage() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ATTACHMENTS": "1"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        // Single-attachment prompt: tile trailing edge must align with its bubble's trailing edge.
        let singleBundle = app.descendants(matching: .any)["chat-attachment-bundle-att1u"].firstMatch
        let singleTile = singleBundle.buttons["chat-attachment-image-0"].firstMatch
        let singleBubble = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'chat-user-bubble' AND label CONTAINS %@", "Single capture from the HUD pass.")
        ).firstMatch
        for _ in 0..<12 where !(singleTile.isHittableOnScreen && singleBubble.isHittableOnScreen) {
            chat.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(singleTile.waitForHittable(timeout: 3), "1-attachment prompt tile should be visible")
        XCTAssertTrue(singleBubble.exists(within: 3), "1-attachment prompt bubble should be visible")
        singleTile.waitForSettledFrame()
        // The bubble's accessibility frame includes its tail, drawn 6 pt past the
        // bubble body (`BubbleTail().offset(x: 6)` in `promptText`); the tile lines up
        // with the body.
        let bubbleTailOverhang: CGFloat = 6
        XCTAssertEqual(
            singleTile.frame.maxX,
            singleBubble.frame.maxX - bubbleTailOverhang,
            accuracy: 2.0,
            "single-attachment tile trailing edge must align with the prompt bubble trailing edge"
        )
        attach(app, "chat-7b-single-\(device)")

        let moreButton = app.buttons["chat-attachment-more"].firstMatch
        for _ in 0..<12 where !moreButton.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(moreButton.waitForHittable(timeout: 3), "5-attachment prompt should show +2 files tile")
        XCTAssertFalse(app.buttons["chat-attachment-file-3"].exists,
                       "4th attachment should stay hidden until +N is tapped")
        moreButton.waitForSettledFrame()
        attach(app, "chat-7b-collapsed-\(device)")

        moreButton.tap()
        let fourthFile = app.buttons["chat-attachment-file-3"].firstMatch
        let lessButton = app.buttons["chat-attachment-less"].firstMatch
        XCTAssertTrue(fourthFile.exists(within: 5), "tapping +N should reveal the remaining files")
        XCTAssertTrue(lessButton.exists(within: 3), "expanded grid should offer collapse")
        fourthFile.waitForSettledFrame()
        attach(app, "chat-7b-expanded-\(device)")

        lessButton.tap()
        XCTAssertTrue(moreButton.exists(within: 5), "tapping Less should collapse back to 3 + +N")

        // Tap the 2nd image thumbnail in the 5-attachment prompt -> opens 1C viewer at index 1.
        let bundleImages = app.buttons.matching(identifier: "chat-attachment-image-1")
        let secondImage = bundleImages.allElementsBoundByIndex.last(where: { $0.isHittableOnScreen }) ?? bundleImages.firstMatch
        XCTAssertTrue(secondImage.waitForHittable(timeout: 4), "2nd image thumbnail should be tappable")
        secondImage.tap()

        let viewer = app.descendants(matching: .any)["chat-image-viewer"].firstMatch
        XCTAssertTrue(viewer.exists(within: 5), "tapping an attachment image opens the 1C image viewer")
        XCTAssertTrue(app.descendants(matching: .any)["chat-image-viewer-filmstrip"].exists(within: 3),
                      "multi-image prompt shows the bottom filmstrip")
        let secondThumb = app.buttons["chat-image-viewer-thumb-1"]
        XCTAssertTrue(secondThumb.exists(within: 3))
        XCTAssertTrue(secondThumb.isSelected, "1C viewer should open starting at the tapped image (index 1)")

        app.buttons["chat-image-viewer-close"].tap()
        XCTAssertTrue(viewer.gone(within: 5), "Close dismisses the 1C image viewer")
    }

    /// 8B: compact 2-row Gitmoot note card with count badge for multi-message notes; tapping
    /// opens the stacked sheet showing full messages fetched via `gitmoot.message.show` and
    /// per-message error fallback when one message fails.
    func testGitmootNoteCardOpensSheetWithFullMessagesAndPerMessageErrorFallback() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = launch("chatview", ["HERDR_MOCK_CHAT_GITMOOT": "1", "HERDR_MOCK_CHAT_FOLD_AGENTS": "0"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let sender = app.buttons.matching(identifier: "chat-agent-sender").matching(NSPredicate(format: "label BEGINSWITH %@", "herdrup-ci")).firstMatch
        for _ in 0..<12 where !sender.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(sender.exists(within: 5), "multi-message Gitmoot note should show sender header")
        sender.waitForSettledFrame()
        attach(app, "chat-8b-card-\(device)")

        sender.tap()
        let sheet = app.descendants(matching: .any)["chat-note-sheet"].firstMatch
        XCTAssertTrue(sheet.exists(within: 5), "tapping the Gitmoot note card should open the sheet")
        XCTAssertTrue(app.staticTexts["Gitmoot · 3 messages"].exists(within: 5),
                      "sheet title should show Gitmoot · 3 messages")
        XCTAssertTrue(app.staticTexts["to herdr-app"].exists(within: 3),
                      "sheet subtitle should show recipient role")
        XCTAssertTrue(app.descendants(matching: .any)["chat-note-message-702409"].exists(within: 6),
                      "full message 702409 should load via gitmoot.message.show")
        let loadedTime = app.staticTexts["chat-note-time-702409"].firstMatch
        XCTAssertTrue(loadedTime.exists(within: 3),
                      "loaded message 702409 should show a formatted received time")
        XCTAssertFalse(loadedTime.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertFalse(loadedTime.label.contains("T14:33:11Z"),
                       "loaded message time should be formatted, not raw RFC3339")
        XCTAssertTrue(app.descendants(matching: .any)["chat-note-message-702411"].exists(within: 6),
                      "full message 702411 should load in parallel")
        XCTAssertTrue(app.descendants(matching: .any)["chat-note-fallback-702424"].exists(within: 6),
                      "failed message 702424 should show plain-language fallback line")
        let fallbackTime = app.staticTexts["chat-note-time-702424"].firstMatch
        XCTAssertTrue(fallbackTime.exists(within: 3),
                      "not_found fallback message 702424 should show a time label from note ts_ms")
        XCTAssertFalse(fallbackTime.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        sheet.waitForSettledFrame()
        attach(app, "chat-8b-sheet-\(device)")

        app.buttons["chat-note-done"].tap()
        XCTAssertTrue(sheet.gone(within: 5))
    }

    /// 8B capability off: when the server does not advertise `gitmoot_message_show`, the sheet
    /// does not call the RPC and renders the parsed excerpt plus a quiet fallback line.
    func testGitmootNoteSheetShowsFallbackWhenCapabilityOff() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_GITMOOT": "unsupported", "HERDR_MOCK_CHAT_FOLD_AGENTS": "0"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let sender = app.buttons.matching(identifier: "chat-agent-sender").matching(NSPredicate(format: "label BEGINSWITH %@", "herdrup-ci")).firstMatch
        for _ in 0..<12 where !sender.isHittableOnScreen { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(sender.exists(within: 5))
        sender.tap()

        let sheet = app.descendants(matching: .any)["chat-note-sheet"].firstMatch
        XCTAssertTrue(sheet.exists(within: 5))
        let fallback = app.descendants(matching: .any)["chat-note-fallback-702409"].firstMatch
        XCTAssertTrue(fallback.exists(within: 5), "capability off should show fallback reason")
        XCTAssertFalse(app.descendants(matching: .any)["chat-note-message-702409"].exists,
                       "capability off must not show fetched full message")

        app.buttons["chat-note-done"].tap()
        XCTAssertTrue(sheet.gone(within: 5))
    }

    /// When the server advertises `transcript_claude`, a Claude Code agent (`keephair`) opens
    /// in Chat with the Chat | Terminal switch (no Topics) and switches to Terminal and back.
    func testClaudeAgentOpensInChatWhenCapabilityEnabled() {
        let app = launch("chatview", ["HERDR_MOCK_TRANSCRIPT_CLAUDE": "1"], still: false)
        openAgent("keephair", in: app)
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 10), "Claude agent should open in Chat when transcript_claude is true")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the mock transcript should load")
        XCTAssertTrue(app.buttons["chat-switch-chat"].exists, "Chat switch should be shown")
        XCTAssertTrue(app.buttons["chat-switch-terminal"].exists, "Terminal switch should be shown")
        XCTAssertFalse(app.buttons["chat-switch-topics"].exists, "Topics remain omp-only")

        app.buttons["chat-switch-terminal"].tap()
        XCTAssertTrue(app.terminalSurface.exists(within: 8), "switching to Terminal should show the terminal")
        app.buttons["chat-switch-chat"].tap()
        XCTAssertTrue(chat.exists(within: 8), "switching back to Chat should restore the chat")
    }
}
