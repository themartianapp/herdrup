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
        XCTAssertTrue(poll(8, every: 0.25) { last.value as? String == "needs you" },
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

    /// The build-310 Agents-search typing freeze (0x8BADF00D): on an ~80-agent roster with
    /// folders (lenscale 13, shrincs 3, crypto 4, herdrup 3, keephair 2), ~64 collapsed idle
    /// agents, and warm panes kept behind the list, typing "i" invalidated the entire
    /// `TerminalHomeView.body` (TabView, PaneKeepAliveContainer, GramView, SettingsView,
    /// SectionTopBar), computed `visibleSections` twice per keystroke, tore down/rebuilt
    /// `.needsYou` across the `search.isEmpty` branch flip, and redrew every un-equatable
    /// `AgentFolderRow` and its 4-avatar grid.
    func testAgentSearchTypingOnLargeFolderedRosterIsolatesHomeAndAvoidsRedrawStorm() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Panes are kept behind the list on iPhone")
        let app = XCUIApplication.launched(mock: "rosterlive", environment: ["HERDR_MOCK_ROSTER_FOLDERS": "1"])
        let jarvis = row(app, "w1:p000")
        XCTAssertTrue(jarvis.exists(within: 15), "the 80-agent foldered roster should be listed")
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
        // Kept: let the open animation and 250 ms counter sample settle before taking baseline.
        Thread.sleep(forTimeInterval: 1.0)
        let before = renders(app)
        XCTAssertGreaterThan(before.home, 0, "the probe counts home renders: \(before)")
        XCTAssertGreaterThan(before.folders, 0, "the probe counts folder renders: \(before)")
        XCTAssertGreaterThan(before.panes, 0, "the opened panes were counted: \(before)")

        // Type "i": opens all 5 folders and uncollapses ~64 idle agents; must stay responsive.
        search.typeText("i")
        let lenscaleAPI = row(app, "w1:p007")
        let firstIdle = row(app, "w1:p032")
        XCTAssertTrue(poll(5, every: 0.25) { lenscaleAPI.exists && firstIdle.exists },
                      "typing 'i' should reveal matching folder and idle rows without freezing")
        let afterFirstCharacter = settledRenders(app)

        // Narrow to "inf": filters down to infra-ops and removes unrelated folders/idle rows.
        search.typeText("nf")
        let infraOps = row(app, "w1:p001")
        XCTAssertTrue(poll(5, every: 0.25) { infraOps.exists && !firstIdle.exists },
                      "typing 'inf' should narrow the list to matching rows")
        let afterNarrowing = settledRenders(app)
        // Further characters change only the query, so the home must not re-evaluate per
        // keystroke. One unrelated pass (a status tick landing in the window) is tolerated
        // (CI j_ef6ddeb4 saw 1); before the fix "nf" re-evaluated it once per character (2).
        XCTAssertLessThanOrEqual(afterNarrowing.home - afterFirstCharacter.home, 1,
                                 "typing more characters must not re-evaluate TerminalHomeView.body per keystroke: \(afterFirstCharacter) → \(afterNarrowing)")

        // Clear search back to "" while keeping the field open.
        let clear = app.buttons["Clear search"].firstMatch
        XCTAssertTrue(clear.exists(within: 5), "Clear search button appears for non-empty query")
        clear.tap()
        XCTAssertTrue(poll(5, every: 0.25) { lenscaleFolder.exists && !firstIdle.exists },
                      "clearing search restores closed folders and collapsed Idle")

        // Kept: let the 250 ms counter sample land.
        Thread.sleep(forTimeInterval: 0.75)
        let after = renders(app)

        // Starting and clearing a query may re-lay out the home once each (CI saw 2–3);
        // before the fix every keystroke re-evaluated it (6 for this sequence).
        XCTAssertLessThanOrEqual(after.home - before.home, 3,
                                 "typing and clearing search must not re-evaluate TerminalHomeView.body per keystroke: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.panes - before.panes, 2,
                                 "hidden keep-alive panes must not redraw while typing in search: \(before) → \(after)")
        // Three non-empty queries ("i", "in", "inf"); one extra pass for a layout re-run is
        // fine (CI saw 4–5). Filtering twice per keystroke (6–8 before the fix) is not.
        XCTAssertLessThanOrEqual(after.filters - before.filters, 5,
                                 "each non-empty keystroke must filter once, not twice: \(before) → \(after)")
        XCTAssertLessThanOrEqual(after.folders - before.folders, 15,
                                 "unchanged folders must skip redraws and not rebuild across every keystroke: \(before) → \(after)")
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
        // Let the transition, initial pane refresh and 250 ms counter sample finish.
        Thread.sleep(forTimeInterval: 1.5)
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

    /// The build-312 background process-exit watchdog (0x8BADF00D, 5.0 s exit timeout):
    /// while backgrounded, the agent-list poll sped up to 5 s (because `liveEvents`
    /// closed), `wasBackgrounded = true` triggered an extra body pass on every kept-alive
    /// pane, and `controlBar` (16 `ComposerQuickKeyLabel`s per pane) stayed mounted in
    /// every warm pane. With 3 warm terminal panes and live events + poll window firing in
    /// the background, none of those may poll or re-evaluate home/pane/quick-key bodies
    /// while backgrounded.
    func testBackgroundedAppWithLiveEventsDoesNotPollOrRedrawHomePanesOrQuickKeys() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "Panes are kept behind the list on iPhone")
        let app = XCUIApplication.launched(mock: "rosterlive")
        let first = row(app, "w1:p000")
        XCTAssertTrue(first.exists(within: 15), "the 105-agent roster should be listed")
        _ = waitForSettledSubscription(app)

        // Warm 3 terminal panes, leaving the 3rd fronted (with its quick-key bar visible).
        let back = app.buttons["Back"].firstMatch
        for pane in ["w1:p000", "w1:p001"] {
            let agent = row(app, pane)
            XCTAssertTrue(poll(5, every: 0.25) { agent.isHittable }, "\(pane) on the list")
            agent.tap()
            XCTAssertTrue(back.exists(within: 10), "\(pane)'s pane should open")
            back.tap()
        }
        let third = row(app, "w1:p002")
        XCTAssertTrue(poll(5, every: 0.25) { third.isHittable }, "w1:p002 on the list")
        third.tap()
        XCTAssertTrue(back.exists(within: 10), "w1:p002's pane should stay fronted")
        // Kept: let the pane's initial renders and 250 ms counter sample settle.
        Thread.sleep(forTimeInterval: 1.0)
        let before = backgroundMetrics(app)
        XCTAssertGreaterThan(before.quickKeys, 0, "the fronted terminal's quick keys were counted: \(before)")

        // Arm the delayed burst (fires after 1.5 s) and immediately background the app.
        app.buttons["live-emit-bg-burst"].tap()
        XCUIDevice.shared.press(.home)
        // Kept: stay in the background past the 1.5 s burst delay, the 2 s burst, and one
        // full 5 s agent.list poll interval.
        Thread.sleep(forTimeInterval: 7.0)

        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15),
                      "the app should return to the foreground")
        XCTAssertTrue(back.exists(within: 10), "the fronted pane should still be up")
        // Kept: let the 250 ms probe refresh its label after returning to foreground.
        Thread.sleep(forTimeInterval: 0.75)
        let after = backgroundMetrics(app)

        XCTAssertEqual(after.bgList, 0,
                       "no 5 s agent.list poll may fire while backgrounded: \(after)")
        XCTAssertEqual(after.bgPub, 0,
                       "no roster publication may mutate @State while backgrounded: \(after)")
        XCTAssertEqual(after.bgHome, 0,
                       "TerminalHomeView.body must not re-evaluate while backgrounded: \(after)")
        XCTAssertEqual(after.bgPanes, 0,
                       "kept-alive TerminalPaneContent.body must not re-evaluate while backgrounded: \(after)")
        XCTAssertEqual(after.bgQuickKeys, 0,
                       "ComposerQuickKeyLabel.body must not evaluate while backgrounded: \(after)")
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

    private func backgroundMetrics(_ app: XCUIApplication)
        -> (quickKeys: Int, bgPub: Int, bgHome: Int, bgPanes: Int, bgQuickKeys: Int, bgList: Int) {
        var values: [String: Int] = [:]
        for id in ["roster-render-counters", "live-events-counters"] {
            let label = app.staticTexts[id].label
            for pair in label.split(separator: " ") {
                let parts = pair.split(separator: "=")
                if parts.count == 2, let value = Int(parts[1]) { values[String(parts[0])] = value }
            }
        }
        return (values["quickKeys"] ?? -1, values["bgPub"] ?? -1, values["bgHome"] ?? -1,
                values["bgPanes"] ?? -1, values["bgQuickKeys"] ?? -1, values["bgList"] ?? -1)
    }
}
