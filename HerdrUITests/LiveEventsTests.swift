import XCTest

/// The home list's live status stream (herdr events v2), over a mock daemon that
/// counts the `agent.list` and `events.subscribe` requests it serves.
///
/// - A streamed status event must move a row by itself: the list count may not move.
/// - A `lagged` line must reload the list, which is the only way the change the
///   stream missed can appear.
/// - A daemon without `events_v2` must keep the 5 s poll and never subscribe.
final class LiveEventsTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    func testStatusEventUpdatesTheRowWithoutReloadingTheList() {
        let app = XCUIApplication.launched(mock: "liveevents")
        let remote = row(app, "build/w1:p2")
        XCTAssertTrue(remote.exists(within: 15), "the federated row should be listed")
        XCTAssertEqual(remote.value as? String, "working")
        let before = waitForSettledSubscription(app)

        app.buttons["live-emit-status"].tap()
        XCTAssertTrue(poll(3, every: 0.25) { remote.value as? String == "needs you" },
                      "the streamed status should move the remote row into needs you")
        XCTAssertEqual(counters(app).list, before, "the row must change from the event, not a reload")

        // Kept: a negative check, past a 5 s poll tick and well short of the 30 s backstop:
        // an open stream replaces the poll.
        Thread.sleep(forTimeInterval: 7)
        XCTAssertEqual(counters(app).list, before, "no 5 s poll while the stream is open")
        XCTAssertEqual(counters(app).subscribe, 1, "one subscription is held, not reopened")
    }

    func testLaggedLineReloadsTheListAndADroppedStreamReconnects() {
        let app = XCUIApplication.launched(mock: "liveevents")
        let lead = row(app, "w1:p1")
        XCTAssertTrue(lead.exists(within: 15), "the local row should be listed")
        XCTAssertEqual(lead.value as? String, "working")
        let before = waitForSettledSubscription(app)

        app.buttons["live-emit-lagged"].tap()
        XCTAssertTrue(poll(4, every: 0.25) { lead.value as? String == "needs you" },
                      "after lagged, the reload must show the change the stream dropped")
        XCTAssertGreaterThan(counters(app).list, before, "lagged must reload agent.list")

        let reloaded = counters(app).list
        app.buttons["live-drop-stream"].tap()
        XCTAssertTrue(poll(8, every: 0.25) { counters(app).subscribe == 2 },
                      "a dropped stream should reconnect after its backoff")
        XCTAssertTrue(poll(4, every: 0.25) { counters(app).list > reloaded },
                      "a reconnect resynchronizes from agent.list")
    }

    func testOlderDaemonKeepsTheFiveSecondPoll() {
        let app = XCUIApplication.launched(mock: "liveevents-legacy")
        let remote = row(app, "build/w1:p2")
        XCTAssertTrue(remote.exists(within: 15), "the federated row should be listed")
        XCTAssertTrue(poll(5, every: 0.25) { counters(app).list >= 1 })
        let before = counters(app).list

        // The daemon's state changes; with no stream, only the poll can show it.
        app.buttons["live-emit-status"].tap()
        XCTAssertTrue(poll(8, every: 0.25) { remote.value as? String == "needs you" },
                      "the 5 s poll should pick up the change")
        XCTAssertTrue(poll(13, every: 0.25) { counters(app).list >= before + 2 },
                      "an old daemon is polled every 5 s")
        XCTAssertEqual(counters(app).subscribe, 0, "no events_v2, no subscription")
    }

    /// The 105-agent watchdog hang (0x8BADF00D): every live event re-rendered the whole list,
    /// every avatar and every pane kept mounted behind it, on the main thread. A burst of 50
    /// status events must reach the list as a few publications that redraw only the rows
    /// that changed, and must not redraw the hidden pane at all. The budgets sit far below
    /// one full redraw per event (50 publications, about 3000 row and avatar bodies over
    /// the 60 open rows, 50 hidden pane bodies) and well above what the changed rows cost.
    func testStatusBurstOnALargeRosterStaysWithinItsRenderBudget() {
        let phone = UIDevice.current.userInterfaceIdiom != .pad
        let app = XCUIApplication.launched(mock: "rosterlive")
        let first = row(app, "w1:p000")
        XCTAssertTrue(first.exists(within: 15), "the 105-agent roster should be listed")
        XCTAssertEqual(first.value as? String, "working")
        _ = waitForSettledSubscription(app)

        if phone {
            // A pane kept mounted behind the list, as after reading one agent and going back.
            first.tap()
            let back = app.buttons["Back"].firstMatch
            XCTAssertTrue(back.exists(within: 10), "the agent's pane should open")
            back.tap()
            XCTAssertTrue(poll(5, every: 0.25) { first.isHittable }, "back on the list")
            // Kept: the pane's open and close renders land before the count is taken.
            Thread.sleep(forTimeInterval: 1.5)
        }
        let before = renders(app)
        XCTAssertGreaterThan(before.rows, 0, "the probe counts row renders: \(before)")

        app.buttons["live-emit-burst"].tap()
        let last = row(app, "w1:p049")
        // Long: on a loaded simulator one query over the 105 rows takes seconds and holds the
        // app's main thread. The budgets below are what this test measures, not the time.
        XCTAssertTrue(poll(30, every: 0.25) { last.value as? String == "needs you" },
                      "the burst's last event should move its row into needs you")
        XCTAssertEqual(first.value as? String, "needs you", "every event of the burst is applied")
        // Kept: the probe polls every 250 ms; the trailing publication and its renders land.
        Thread.sleep(forTimeInterval: 1)
        let after = renders(app)

        XCTAssertLessThanOrEqual(after.publications - before.publications, 15,
                                 "50 events publish about once per 250 ms, not once each: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.rows - before.rows, 400,
                                 "only the rows that changed redraw: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.avatars - before.avatars, 400,
                                 "only the changed agents' avatars redraw: \(before) → \(after)")
        if phone {
            XCTAssertGreaterThan(before.panes, 0, "the opened pane was counted: \(before)")
            XCTAssertLessThanOrEqual(after.panes - before.panes, 2,
                                     "the pane hidden behind the list does not redraw with it: \(before) → \(after)")
        }
    }

    /// The Agents-search watchdog hang (0x8BADF00D, builds 307-309): the search's keyboard
    /// redrew and relaid out every pane kept warm behind the list, on every keyboard frame.
    /// Opening the search, typing and closing it must not redraw the hidden panes.
    func testAgentSearchKeyboardDoesNotRedrawPanesKeptBehindTheList() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Panes are kept behind the list on iPhone")
        let app = XCUIApplication.launched(mock: "rosterlive")
        XCTAssertTrue(row(app, "w1:p000").exists(within: 15), "the roster should be listed")
        _ = waitForSettledSubscription(app)
        let back = app.buttons["Back"].firstMatch
        for pane in ["w1:p000", "w1:p001", "w1:p002"] {
            let agent = row(app, pane)
            XCTAssertTrue(poll(5, every: 0.25) { agent.isHittable }, "\(pane) on the list")
            agent.tap()
            XCTAssertTrue(back.exists(within: 10), "\(pane)'s pane should open")
            back.tap()
        }
        XCTAssertTrue(poll(5, every: 0.25) { row(app, "w1:p000").isHittable }, "back on the list")
        // Kept: the panes' open and close renders land before the count is taken.
        Thread.sleep(forTimeInterval: 1.5)
        let before = renders(app)
        XCTAssertGreaterThan(before.panes, 0, "the opened panes were counted: \(before)")

        let toggle = app.buttons["agent-search-toggle"].firstMatch
        toggle.tap()
        let search = app.textFields["agent-search"]
        XCTAssertTrue(search.exists(within: 5), "the search field opens")
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5), "the software keyboard is what this test exercises")
        search.typeText("agent-00")
        XCTAssertTrue(poll(5, every: 0.25) { row(app, "w1:p002").exists && !row(app, "w1:p049").exists },
                      "the search filters the list")
        toggle.tap()
        XCTAssertTrue(poll(5, every: 0.25) { !app.keyboards.firstMatch.exists }, "closing the search hides the keyboard")
        // Kept: the keyboard's hide animation and the probe's 250 ms sample land.
        Thread.sleep(forTimeInterval: 1)
        let after = renders(app)
        XCTAssertLessThanOrEqual(after.panes - before.panes, 2,
                                 "the hidden panes do not redraw for the search keyboard: \(before) → \(after)")
    }

    /// The build-310 Agents-search typing freeze (0x8BADF00D): on a 150-agent roster with
    /// folders (lenscale 13, shrincs 3, crypto 4, herdrup 3, keephair 2), 134 collapsed idle
    /// agents, and warm panes kept behind the list, typing "i" invalidated the entire
    /// `TerminalHomeView.body` (TabView, PaneKeepAliveContainer, GramView, SettingsView,
    /// SectionTopBar), computed `visibleSections` twice per keystroke, expanded every folder
    /// and idle section into an eager stack, and redrew every row and folder.
    func testAgentSearchTypingOnLargeFolderedRosterIsolatesHomeAndAvoidsRedrawStorm() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Panes are kept behind the list on iPhone")
        let app = XCUIApplication.launched(mock: "rosterlive", environment: ["HERDR_MOCK_ROSTER_FOLDERS": "1"])
        let jarvis = row(app, "w1:p000")
        XCTAssertTrue(jarvis.exists(within: 15), "the 150-agent foldered roster should be listed")
        let lenscaleFolder = app.descendants(matching: .any).matching(identifier: "agent-folder-lenscale").firstMatch
        XCTAssertTrue(lenscaleFolder.exists(within: 10), "the closed lenscale folder should be listed")
        _ = waitForSettledSubscription(app)

        // Keep 3 warm panes mounted behind the list, as after visiting a few agents.
        let back = app.buttons["Back"].firstMatch
        for pane in ["w1:p000", "w1:p001", "w1:p002"] {
            let agent = row(app, pane)
            XCTAssertTrue(poll(5, every: 0.25) { agent.isHittable }, "\(pane) on the list")
            agent.tap()
            XCTAssertTrue(back.exists(within: 10), "\(pane)'s pane should open")
            back.tap()
        }
        XCTAssertTrue(poll(5, every: 0.25) { jarvis.isHittable }, "back on the list")

        // Open search and let the keyboard appear before measuring typing cost.
        let toggle = app.buttons["agent-search-toggle"].firstMatch
        toggle.tap()
        let search = app.textFields["agent-search"]
        XCTAssertTrue(search.exists(within: 5), "the search field opens")
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5), "the software keyboard opens")
        let before = settledRenders(app)
        XCTAssertGreaterThan(before.home, 0, "the probe counts home renders: \(before)")
        XCTAssertGreaterThan(before.folders, 0, "the probe counts folder renders: \(before)")
        XCTAssertGreaterThan(before.panes, 0, "the opened panes were counted: \(before)")

        // Type "i": matches all 150 agents (including closed folders and collapsed idle),
        // but search renders a flat LazyVStack so only O(visible) rows materialize.
        search.typeText("i")
        let lenscaleAPI = row(app, "w1:p007")
        XCTAssertTrue(poll(5, every: 0.25) { lenscaleAPI.exists },
                      "typing 'i' should reveal matching closed-folder rows without freezing")
        let afterFirstCharacter = settledRenders(app)
        XCTAssertLessThanOrEqual(afterFirstCharacter.rows - before.rows, 25,
                                 "typing 'i' on 150 agents must materialize only visible rows, not all 150: \(before) → \(afterFirstCharacter)")
        XCTAssertEqual(afterFirstCharacter.folders - before.folders, 0,
                       "flat lazy search must not build folder rows while searching: \(before) → \(afterFirstCharacter)")

        // Narrow to "inf": filters down to infra-ops and removes unrelated matches.
        search.typeText("nf")
        let infraOps = row(app, "w1:p001")
        XCTAssertTrue(poll(5, every: 0.25) { infraOps.exists && !lenscaleAPI.exists },
                      "typing 'inf' should narrow the list to matching rows")
        let afterNarrowing = settledRenders(app)
        // Further characters change only the query, so the home must not re-evaluate per
        // keystroke. One unrelated pass (a status tick landing in the window) is tolerated
        // (CI j_ef6ddeb4 saw 1); before the fix "nf" re-evaluated it once per character (2).
        XCTAssertLessThanOrEqual(afterNarrowing.home - afterFirstCharacter.home, 1,
                                 "typing more characters must not re-evaluate TerminalHomeView.body per keystroke: \(afterFirstCharacter) → \(afterNarrowing)")
        XCTAssertLessThanOrEqual(afterNarrowing.rows - afterFirstCharacter.rows, 20,
                                 "narrowing search must evaluate at most O(visible) rows: \(afterFirstCharacter) → \(afterNarrowing)")

        // Clear search back to "" while keeping the field open.
        let clear = app.buttons["Clear search"].firstMatch
        XCTAssertTrue(clear.exists(within: 5), "Clear search button appears for non-empty query")
        clear.tap()
        XCTAssertTrue(poll(5, every: 0.25) { lenscaleFolder.exists && !lenscaleAPI.exists },
                      "clearing search restores closed folders and collapsed Idle")
        let after = settledRenders(app)

        // Starting and clearing a query may re-lay out the home once each (CI saw 2–3);
        // before the fix every keystroke re-evaluated it (6 for this sequence).
        XCTAssertLessThanOrEqual(after.home - before.home, 3,
                                 "typing and clearing search must not re-evaluate TerminalHomeView.body per keystroke: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.panes - before.panes, 2,
                                 "hidden keep-alive panes must not redraw while typing in search: \(before) → \(after)")
        // Three non-empty queries ("i", "in", "inf"), with debounce coalescing fast edits.
        XCTAssertLessThanOrEqual(after.filters - before.filters, 5,
                                 "each non-empty keystroke must filter at most once: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.folders - before.folders, 15,
                                 "unchanged folders must skip redraws and not rebuild across every keystroke: \(before) → \(after)")
    }

    /// Bounded search cost on a 150-agent foldered roster + per-pane wake isolation:
    /// typing several characters that each match >130 agents must evaluate at most O(visible)
    /// rows per keystroke (<= 20 after initial switch), and another agent's hibernate/wake
    /// transitions must not re-render hidden kept-alive panes.
    func testLargeFolderedRosterSearchBoundsRowsPerKeystrokeAndIsolatesHiddenPaneWake() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Panes are kept behind the list on iPhone")
        let app = XCUIApplication.launched(mock: "rosterlive", environment: ["HERDR_MOCK_ROSTER_FOLDERS": "1"])
        let jarvis = row(app, "w1:p000")
        XCTAssertTrue(jarvis.exists(within: 15), "the 150-agent foldered roster should be listed")
        _ = waitForSettledSubscription(app)

        // Mount 3 warm panes behind the list (`w1:p000`..`w1:p002`).
        let back = app.buttons["Back"].firstMatch
        for pane in ["w1:p000", "w1:p001", "w1:p002"] {
            let agent = row(app, pane)
            XCTAssertTrue(poll(5, every: 0.25) { agent.isHittable }, "\(pane) on the list")
            agent.tap()
            XCTAssertTrue(back.exists(within: 10), "\(pane)'s pane should open")
            back.tap()
        }
        XCTAssertTrue(poll(5, every: 0.25) { jarvis.isHittable }, "back on the list")

        // Open search and settle before measuring typing cost.
        let toggle = app.buttons["agent-search-toggle"].firstMatch
        toggle.tap()
        let search = app.textFields["agent-search"]
        XCTAssertTrue(search.exists(within: 5), "the search field opens")
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5), "the software keyboard opens")
        let before = settledRenders(app)
        XCTAssertGreaterThan(before.panes, 0, "the opened panes were counted: \(before)")

        // Type "i" (150 matches), then "d", "l", "e" (>130 matches each): each step must
        // stay O(visible) rather than materializing all ~130-150 matching rows.
        search.typeText("i")
        XCTAssertTrue(poll(5, every: 0.25) { row(app, "w1:p007").exists },
                      "typing 'i' should reveal matching rows")
        let step1 = settledRenders(app)
        XCTAssertLessThanOrEqual(step1.rows - before.rows, 25,
                                 "initial 'i' on 150 agents must stay O(visible): \(before) → \(step1)")
        XCTAssertEqual(step1.folders - before.folders, 0,
                       "search must not render folder rows: \(before) → \(step1)")

        search.typeText("d")
        let step2 = settledRenders(app)
        XCTAssertLessThanOrEqual(step2.rows - step1.rows, 20,
                                 "typing 'd' (>130 matches) must stay O(visible): \(step1) → \(step2)")

        search.typeText("l")
        let step3 = settledRenders(app)
        XCTAssertLessThanOrEqual(step3.rows - step2.rows, 20,
                                 "typing 'l' (>130 matches) must stay O(visible): \(step2) → \(step3)")

        search.typeText("e")
        XCTAssertTrue(poll(5, every: 0.25) { row(app, "w1:p010").exists || row(app, "w1:p032").exists },
                      "typing 'idle' should reveal collapsed idle agents at the top of search results")
        let step4 = settledRenders(app)
        XCTAssertLessThanOrEqual(step4.rows - step3.rows, 20,
                                 "typing 'e' (>130 matches) must stay O(visible): \(step3) → \(step4)")
        XCTAssertLessThanOrEqual(step4.panes - before.panes, 2,
                                 "hidden panes must not redraw during search typing: \(before) → \(step4)")

        // Close search so the software keyboard clears the bottom harness controls while
        // keeping the 3 warm panes mounted behind the list.
        toggle.tap()
        XCTAssertTrue(poll(5, every: 0.25) { !app.keyboards.firstMatch.exists },
                      "closing search hides the keyboard")
        let beforeWake = settledRenders(app)

        // Emit 5 hibernate/wake cycles (10 wake transitions) on an unrelated pane (`w1:p010`).
        // With per-pane wake observation, none of the 3 hidden panes (`w1:p000`..`w1:p002`)
        // may re-render; before the fix, observing `PaneWakeStore.tracker` redrew all 3 on
        // every transition (~30 pane bodies).
        let wakeButton = app.buttons["live-emit-wake"].firstMatch
        XCTAssertTrue(wakeButton.exists(within: 5), "wake burst control should be available")
        wakeButton.tap()
        Thread.sleep(forTimeInterval: 0.8)
        let afterWake = settledRenders(app)
        XCTAssertLessThanOrEqual(afterWake.panes - beforeWake.panes, 2,
                                 "another agent's wake changes must not re-render hidden panes: \(beforeWake) → \(afterWake)")
    }

    /// In compact width the terminal covers the whole list. A background burst still
    /// updates the live board, but neither a pane nor the covered rows need rebuilding.
    func testStatusBurstBehindAnOpenPhonePaneKeepsThePaneResponsive() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "The iPad sidebar stays visible")
        let app = XCUIApplication.launched(mock: "rosterlive")
        let first = row(app, "w1:p000")
        XCTAssertTrue(first.exists(within: 15))
        _ = waitForSettledSubscription(app)
        first.tap()
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.exists(within: 10))
        // Let the transition, initial pane refresh and 250 ms counter sample finish, and pass
        // the 5 s after which a published roster moves the rows' ages on: the hidden rows must
        // not redraw for that either.
        Thread.sleep(forTimeInterval: 5.5)
        let before = renders(app)
        XCTAssertGreaterThan(before.panes, 0)
        XCTAssertGreaterThan(before.rows, 0)
        app.buttons["live-emit-burst"].tap()
        XCTAssertTrue(poll(8, every: 0.25) { renders(app).publications > before.publications })
        // The 50 events span one second, followed by a coalescing window and a sample.
        Thread.sleep(forTimeInterval: 1.5)
        let after = renders(app)
        XCTAssertLessThanOrEqual(after.rows - before.rows, 2, "covered rows: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.panes - before.panes, 2, "front pane: \(before) → \(after)")
        back.tap()
        XCTAssertTrue(poll(5, every: 0.25) { first.value as? String == "needs you" })
        XCTAssertEqual(row(app, "w1:p049").value as? String, "needs you")
    }

    /// Probe for the iOS agent-search 0x8BADF00D freeze (v1.3.74 / main): exercises both
    /// compact (warm panes behind list) and regular/wide (pane open beside/under sidebar)
    /// layouts with 1-line, 3-line and 8-line drafts, Chat and Terminal modes, focused
    /// composer before opening search, and live roster events while search is open.
    func testAgentSearchFreezeProbe() {
        let app = XCUIApplication.launched(
            mock: "rosterlive",
            environment: [
                "HERDR_MOCK_ROSTER_FOLDERS": "1",
                "HERDR_MOCK_ROSTER_CHAT": "1",
            ]
        )
        let first = row(app, "w1:p000")
        XCTAssertTrue(first.exists(within: 15), "the 150-agent foldered roster should be listed")
        _ = waitForSettledSubscription(app)

        var logLines: [String] = []
        func sample(_ label: String) -> String {
            let s = app.staticTexts["roster-render-counters"].label
            logLines.append("\(label): \(s)")
            print("FREEZE_PROBE \(label): \(s)")
            return s
        }

        let back = app.buttons["Back"].firstMatch
        let sidebarToggle = app.buttons["terminal-sidebar-toggle"].firstMatch
        let replyInput = app.textViews["terminal-reply-input"].firstMatch
        let searchToggle = app.buttons["agent-search-toggle"].firstMatch
        let searchField = app.textFields["agent-search"].firstMatch

        func ensureSidebarVisible() {
            if !searchToggle.exists {
                if back.exists && back.waitForHittable(timeout: 2) {
                    back.tap()
                } else if sidebarToggle.exists && sidebarToggle.waitForHittable(timeout: 2) {
                    sidebarToggle.tap()
                }
            }
            _ = searchToggle.waitForHittable(timeout: 5)
        }

        func openPaneAndTypeDraft(_ pane: String, draft: String, switchToTerminal: Bool = false) {
            ensureSidebarVisible()
            let agent = row(app, pane)
            XCTAssertTrue(agent.waitForHittable(timeout: 5), "\(pane) on list")
            agent.tap()
            XCTAssertTrue(replyInput.exists(within: 10), "\(pane) reply input should exist")
            if switchToTerminal {
                let termBtn = app.buttons["Terminal"].firstMatch
                if termBtn.exists && termBtn.waitForHittable(timeout: 2) {
                    termBtn.tap()
                }
            }
            XCTAssertTrue(replyInput.waitForHittable(timeout: 5), "\(pane) reply input hittable")
            replyInput.tap()
            replyInput.typeText(draft)
        }

        // Seed 3 warm panes with 1-line, 3-line, and 8-line drafts.
        openPaneAndTypeDraft("w1:p000", draft: "one line draft")
        openPaneAndTypeDraft("w1:p001", draft: "line one\nline two\nline three")
        openPaneAndTypeDraft("w1:p002", draft: "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8")

        // Phase A: open Search while w1:p002 (8-line draft, Chat) is warm/open & composer focused.
        ensureSidebarVisible()
        _ = sample("before-search-A-chat-8line")
        let beforeA = composerCount(app)
        searchToggle.tap()
        XCTAssertTrue(searchField.exists(within: 5), "search field opens (A)")
        for sec in 1...3 {
            Thread.sleep(forTimeInterval: 1.0)
            _ = sample("open-search-A-t\(sec)s")
        }
        searchField.typeText("i")
        Thread.sleep(forTimeInterval: 1.5)
        _ = sample("typed-i-A")
        let burstBtn = app.buttons["live-emit-burst"].firstMatch
        if burstBtn.exists && burstBtn.waitForHittable(timeout: 2) {
            burstBtn.tap()
            Thread.sleep(forTimeInterval: 1.5)
            _ = sample("burst-while-search-A")
        }
        let afterA = composerCount(app)
        searchToggle.tap()
        Thread.sleep(forTimeInterval: 1.0)
        _ = sample("closed-search-A")

        // Phase B: switch w1:p002 to Terminal mode with 8-line draft, open Search.
        openPaneAndTypeDraft("w1:p002", draft: "", switchToTerminal: true)
        ensureSidebarVisible()
        _ = sample("before-search-B-term-8line")
        let beforeB = composerCount(app)
        searchToggle.tap()
        XCTAssertTrue(searchField.exists(within: 5), "search field opens (B)")
        for sec in 1...3 {
            Thread.sleep(forTimeInterval: 1.0)
            _ = sample("open-search-B-t\(sec)s")
        }
        let afterB = composerCount(app)
        searchToggle.tap()
        Thread.sleep(forTimeInterval: 1.0)
        _ = sample("closed-search-B")

        let report = logLines.joined(separator: "\n")
        let attachment = XCTAttachment(string: report)
        attachment.name = "freeze-probe-report"
        attachment.lifetime = .keepAlways
        add(attachment)

        // Flag any runaway composer re-evaluation loop (> 80 evaluations during a single search open).
        XCTAssertLessThan(afterA - beforeA, 80, "Runaway AdaptiveComposer loop in Phase A:\n\(report)")
        XCTAssertLessThan(afterB - beforeB, 80, "Runaway AdaptiveComposer loop in Phase B:\n\(report)")
    }

    /// Wide iPhone Duo (669pt) + folding/unfolding + pinned/unpinned sidebar probe.
    /// Runs on iPad simulator using HERDR_LAYOUT_TRANSITIONS=1 so we can switch between
    /// duo (669pt regular), compact (390pt folded), and regular (1032pt) in one run.
    func testDuoSearchFreezeProbe() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom != .pad, "Needs iPad to host 669pt Duo + 390pt Compact")
        let app = XCUIApplication.launched(
            mock: "rosterlive",
            environment: [
                "HERDR_MOCK_ROSTER_FOLDERS": "1",
                "HERDR_MOCK_ROSTER_CHAT": "1",
                "HERDR_LAYOUT_TRANSITIONS": "1",
            ]
        )
        let first = row(app, "w1:p000")
        XCTAssertTrue(first.exists(within: 15), "the 150-agent foldered roster should be listed")
        _ = waitForSettledSubscription(app)

        var logLines: [String] = []
        func sample(_ label: String) -> String {
            let s = app.staticTexts["roster-render-counters"].label
            logLines.append("\(label): \(s)")
            print("DUO_FREEZE_PROBE \(label): \(s)")
            return s
        }

        func setLayout(_ name: String) {
            let btn = app.buttons["fixture-layout-\(name)"].firstMatch
            XCTAssertTrue(btn.waitForHittable(timeout: 5), "layout button \(name)")
            btn.tap()
            XCTAssertTrue(poll(5, every: 0.1) { app.staticTexts["fixture-layout-state"].label == name })
            Thread.sleep(forTimeInterval: 0.5)
        }

        let sidebarToggle = app.buttons["terminal-sidebar-toggle"].firstMatch
        let replyInput = app.textViews["terminal-reply-input"].firstMatch
        let searchToggle = app.buttons["agent-search-toggle"].firstMatch
        let searchField = app.textFields["agent-search"].firstMatch
        let back = app.buttons["Back"].firstMatch

        func ensureSidebarOpen() {
            if !searchToggle.exists {
                if sidebarToggle.exists && sidebarToggle.waitForHittable(timeout: 2) {
                    sidebarToggle.tap()
                } else if back.exists && back.waitForHittable(timeout: 2) {
                    back.tap()
                }
            }
            _ = searchToggle.waitForHittable(timeout: 5)
        }

        // 1. Start in Duo (669pt, regular width, unpinned overlay sidebar).
        // Open 3 panes with 1-line, 3-line, 8-line drafts.
        for (pane, draft) in [
            ("w1:p000", "one line draft"),
            ("w1:p001", "line one\nline two\nline three"),
            ("w1:p002", "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8"),
        ] {
            ensureSidebarOpen()
            let r = row(app, pane)
            XCTAssertTrue(r.waitForHittable(timeout: 5))
            r.tap()
            XCTAssertTrue(replyInput.waitForHittable(timeout: 8))
            replyInput.tap()
            replyInput.typeText(draft)
        }

        // 2. Duo unpinned: open sidebar over w1:p002 (8-line draft) and tap Search.
        ensureSidebarOpen()
        _ = sample("duo-unpinned-before")
        let b1 = composerCount(app)
        searchToggle.tap()
        XCTAssertTrue(searchField.exists(within: 5), "duo unpinned search opens")
        for s in 1...3 {
            Thread.sleep(forTimeInterval: 1.0)
            _ = sample("duo-unpinned-t\(s)s")
        }
        searchField.typeText("i")
        Thread.sleep(forTimeInterval: 1.0)
        _ = sample("duo-unpinned-typed-i")
        let a1 = composerCount(app)
        searchToggle.tap()
        Thread.sleep(forTimeInterval: 0.5)

        // 3. Duo PINNED (sidebar beside open pane): focus composer first, then tap Search!
        let pinBtn = app.buttons["Pin sidebar"].firstMatch
        if pinBtn.exists && pinBtn.waitForHittable(timeout: 2) {
            pinBtn.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        if replyInput.exists && replyInput.waitForHittable(timeout: 3) {
            replyInput.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        _ = sample("duo-pinned-focused-before")
        let b2 = composerCount(app)
        if searchToggle.waitForHittable(timeout: 5) {
            searchToggle.tap()
            XCTAssertTrue(searchField.exists(within: 5), "duo pinned search opens")
            for s in 1...3 {
                Thread.sleep(forTimeInterval: 1.0)
                _ = sample("duo-pinned-t\(s)s")
            }
            searchField.typeText("i")
            Thread.sleep(forTimeInterval: 1.0)
            _ = sample("duo-pinned-typed-i")
            searchToggle.tap()
            Thread.sleep(forTimeInterval: 0.5)
        }
        let a2 = composerCount(app)

        // 4. Fold to compact (390pt) -> open Search -> unfold back to duo (669pt) -> open Search.
        setLayout("compact")
        ensureSidebarOpen()
        _ = sample("folded-compact-before")
        let b3 = composerCount(app)
        searchToggle.tap()
        XCTAssertTrue(searchField.exists(within: 5), "folded compact search opens")
        for s in 1...3 {
            Thread.sleep(forTimeInterval: 1.0)
            _ = sample("folded-compact-t\(s)s")
        }
        let a3 = composerCount(app)
        // Unfold WHILE search is open!
        setLayout("duo")
        for s in 1...3 {
            Thread.sleep(forTimeInterval: 1.0)
            _ = sample("unfolded-while-search-t\(s)s")
        }
        let a4 = composerCount(app)

        let report = logLines.joined(separator: "\n")
        let attachment = XCTAttachment(string: report)
        attachment.name = "duo-freeze-probe-report"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertLessThan(a1 - b1, 80, "Runaway loop in duo-unpinned:\n\(report)")
        XCTAssertLessThan(a2 - b2, 80, "Runaway loop in duo-pinned:\n\(report)")
        XCTAssertLessThan(a3 - b3, 80, "Runaway loop in folded-compact:\n\(report)")
        XCTAssertLessThan(a4 - a3, 80, "Runaway loop in unfolded-while-search:\n\(report)")
    }

    private func composerCount(_ app: XCUIApplication) -> Int {
        let label = app.staticTexts["roster-render-counters"].label
        for pair in label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, parts[0] == "comp", let value = Int(parts[1]) { return value }
        }
        return -1
    }

    // MARK: - Helpers

    private func renders(_ app: XCUIApplication)
        -> (publications: Int, rows: Int, avatars: Int, panes: Int, home: Int, folders: Int, filters: Int) {
        let label = app.staticTexts["roster-render-counters"].label
        var values: [String: Int] = [:]
        for pair in label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, let value = Int(parts[1]) { values[String(parts[0])] = value }
        }
        return (values["pub"] ?? -1, values["rows"] ?? -1, values["avatars"] ?? -1, values["panes"] ?? -1,
                values["home"] ?? -1, values["folders"] ?? -1, values["filters"] ?? -1)
    }

    /// The counters once they stop moving: a render the previous keystroke caused can land
    /// after a fixed wait on a loaded simulator and be blamed on the next keystroke.
    private func settledRenders(_ app: XCUIApplication)
        -> (publications: Int, rows: Int, avatars: Int, panes: Int, home: Int, folders: Int, filters: Int) {
        let label = app.staticTexts["roster-render-counters"]
        var last = label.label
        for _ in 0..<12 {
            // Kept: two 250 ms counter samples per check.
            Thread.sleep(forTimeInterval: 0.6)
            let now = label.label
            if now == last { break }
            last = now
        }
        return renders(app)
    }

    private func row(_ app: XCUIApplication, _ pane: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "agent-row-\(pane)").firstMatch
    }

    /// Waits for the subscription and the reload its acknowledgement triggers, then
    /// returns the settled `agent.list` count.
    private func waitForSettledSubscription(_ app: XCUIApplication) -> Int {
        XCTAssertTrue(poll(10, every: 0.25) { counters(app).subscribe == 1 && counters(app).list >= 2 },
                      "the capability should open one subscription and resynchronize")
        // Kept: a quiet window so a reload still in flight lands before the count is taken,
        // and is not later mistaken for a poll or an event-driven reload.
        Thread.sleep(forTimeInterval: 1)
        return counters(app).list
    }

    private func counters(_ app: XCUIApplication) -> (list: Int, subscribe: Int) {
        let label = app.staticTexts["live-events-counters"].label
        var values: [String: Int] = [:]
        for pair in label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, let value = Int(parts[1]) { values[String(parts[0])] = value }
        }
        return (values["list"] ?? -1, values["subscribe"] ?? -1)
    }
}
