import XCTest

/// Exercise Gram through its real tab/sidebar host. A standalone GramView deliberately
/// omits the regular-width header: Read all, search and the conversations belong to the
/// host's sidebar there.
///
/// Strings come from the mock `gram.list` (MockWireFixtures.gramList), the design's sample
/// conversation, newest first: g1 your "Great, ship it." to vetrina; g2 clientloop (relayed
/// from hetzner-1) with a one-line code fence and a zip; g3 a vetrina image; g4 vetrina's
/// 11-line "Deployed." report that folds at 8 lines; g5 a queue post grabbed by ci-watch; g6
/// trend-scout's "Digest ready" (relayed); g10 a LOCAL clientloop's "Lint is clean on my branch."
/// (two agents share the name clientloop); g7–g9 yesterday's vetrina thread. g2–g4 are unread,
/// so the feed opens at g4 under the "3 unread" rule; `HERDR_MOCK_GRAM_READ` reads them all,
/// and the feed then opens at the newest message (g1).
final class GramTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    /// iPad and Mac draw Gram in the split view: the sidebar holds search, the conversations
    /// and Read all. iPhone keeps them on the page (search button, the "Gram ›" pill's sheet).
    private var hasSidebar: Bool { UIDevice.current.userInterfaceIdiom != .phone }

    /// The Gram page in the `list` mock. A test that adds no environment shares the running
    /// app with the one before it (XCUIApplication.reused: reset, not relaunched);
    /// `testReuseResetMatchesAFreshLaunch` holds the reset to what a fresh launch shows.
    private func launchGram(environment: [String: String] = [:]) -> XCUIApplication {
        let app = environment.isEmpty
            ? XCUIApplication.reused(mock: "list")
            : XCUIApplication.launched(mock: "list", environment: environment)
        openGramTab(app)
        return app
    }

    private func openGramTab(_ app: XCUIApplication) {
        let tab = app.buttons["Gram"].firstMatch
        XCTAssertTrue(tab.exists(within: 10))
        tab.tap()
    }

    /// What the Gram page and the mock daemon say, once it holds still: where the feed opens
    /// (the unread rule), the posts, file fetches and older pages the mock answered, and the
    /// saved badges drawn.
    private struct GramState: Equatable {
        var unreadRule: String
        var postCalls: String
        var getFileCalls: String
        var listPages: String
        var savedBadges: Int
    }

    private func gramState(_ app: XCUIApplication) -> GramState {
        XCTAssertTrue(app.descendants(matching: .any)["gram-bubble-g4"].exists(within: 10),
                      "the Gram page should load the mock inbox")
        // Three reads of six queries each: about 1.5 s on a quiet Mac, but a loaded one took
        // up to 10 s a query (#1053 pilot run 3), so the budget is the loaded case's.
        let read = waitForStable(timeout: 45, interval: 0.5, matches: 2) { () -> GramState in
            let rule = probe(app, "gram-unread-rule")
            return GramState(unreadRule: rule.exists ? rule.label : "none",
                             postCalls: probe(app, "gram-post-calls").label,
                             getFileCalls: probe(app, "gram-get-file-calls").label,
                             listPages: probe(app, "gram-list-pages").label,
                             savedBadges: app.descendants(matching: .any)
                                .matching(identifier: "gram-saved-badge").count)
        }
        XCTAssertTrue(read.stable, "the Gram page should settle; last read \(read.value)")
        return read.value
    }

    /// The reuse reset (App/UITestReset.swift) leaves nothing of the test before: an app that
    /// saved a message, posted one, and scrolled to prefetch an image (the rows it showed are
    /// marked read), with a message menu still open, reads after the reset exactly as a fresh
    /// launch does.
    func testReuseResetMatchesAFreshLaunch() {
        let fresh = XCUIApplication.launched(mock: "list")
        openGramTab(fresh)
        let expected = gramState(fresh)
        XCTAssertEqual(expected.unreadRule, "3 unread", "precondition: a fresh launch opens at the unread rule")

        // Not the app above: reused(mock:) launches its own, which the next call resets.
        let app = launchGram()
        let bubble = app.descendants(matching: .any)["gram-bubble-g4"]
        XCTAssertTrue(bubble.exists(within: 10), "g4 should draw")
        bubble.press(forDuration: 1.2)
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.exists(within: 5), "the message menu offers Save")
        save.tap()
        XCTAssertTrue(bubble.descendants(matching: .any)["gram-saved-badge"].exists(within: 3),
                      "a saved message shows its badge")
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("Left behind")
        app.buttons["gram-send-button"].tap()
        _ = waitForPostCall(app, containing: "text=Left behind")
        let card = attachmentCard(app, message: "g3")
        XCTAssertTrue(card.exists(within: 10), "the image should draw as an image card")
        reveal(card, in: app, older: true)
        XCTAssertTrue(waitForLabel(probe(app, "gram-image-preview-g3"), matching: "preview", timeout: 8),
                      "the image preview should land")
        let dirtied = gramState(app)
        XCTAssertNotEqual(dirtied, expected, "precondition: the test changed what the probes read")
        // Last, so it stays open over the page into the reset.
        bubble.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Unsave"].firstMatch.exists(within: 5), "the message menu should open")

        let reset = launchGram()
        XCTAssertEqual(gramState(reset), expected, "after the reset the Gram page should read as on a fresh launch")
    }

    /// The search field: in the sidebar on iPad/Mac (always there, no toggle on the page),
    /// behind the page's search button on iPhone.
    private func openSearchField(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["gram-search-field"]
        if hasSidebar {
            XCTAssertTrue(field.exists(within: 5), "the sidebar should hold the Gram search")
            XCTAssertFalse(app.buttons["gram-search"].exists,
                           "with the sidebar's field the page shows no search toggle of its own")
        } else {
            let toggle = app.buttons["gram-search"]
            XCTAssertTrue(toggle.exists(within: 5), "the header should offer search")
            XCTAssertTrue(toggle.isHittableOnScreen, "the newest message must not cover the search control")
            toggle.tap()
            XCTAssertTrue(field.exists(within: 5), "the search button should reveal the search field")
        }
        return field
    }

    /// Waits until Read all reports nothing unread. iPad/Mac: the sidebar button renders only
    /// while something is unread, so gone means zero. iPhone: the sheet's button stays and
    /// carries the count as its value ("3 unread"), which empties only at zero; disabled alone
    /// would also match the pass still in flight, or a pass that marked nothing.
    private func waitUntilNothingUnread(_ readAll: XCUIElement, timeout: TimeInterval) -> Bool {
        let zero = hasSidebar
            ? NSPredicate(format: "exists == false")
            : NSPredicate(format: "exists == true AND NOT (value CONTAINS %@)", "unread")
        return waitForPredicate(zero, object: readAll, timeout: timeout)
    }

    func testGramPageRenders() {
        let app = launchGram()

        // A canned agent->owner message's sender label should appear: the bare agent name,
        // its machine ("· hetzner-1") a separate span.
        // The wait covers the mock gram.list loading and laying out the rows.
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10),
                      "an agent->owner message should render its sender")
        // With unread messages the feed opens where they begin (owner 2026-10-29): the
        // "3 unread" rule above g4, on screen below the floating header. This pinned the
        // newest message (g1) before; with nothing unread it still opens there (below).
        assertOpensAtTheUnreadRule(app, count: 3)

        // g4 and g3 are one vetrina group, 30 seconds apart: the second shows its time too,
        // under its picture.
        let time = app.staticTexts["gram-time-g3"]
        XCTAssertTrue(time.exists(within: 5), "the second message of a group should show its time")
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("jmm")
        XCTAssertEqual(time.label, "Received \(formatter.string(from: Date(timeIntervalSince1970: 1_723_041_160)))")
        XCTAssertGreaterThanOrEqual(time.frame.minY, app.otherElements["gram-bubble-g3"].frame.maxY,
                                    "the time sits under the message, never on it")

        attach(app, "gram-page")
    }

    /// With nothing unread the feed opens at the NEWEST message (g1, the owner's reply), as
    /// Messages does, not part-way up: a lazy feed once opened mid-history on iPhone.
    func testGramOpensAtTheNewestWhenNothingIsUnread() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_READ": "1"])
        let newest = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(newest.exists(within: 10), "the newest message should be laid out")
        XCTAssertTrue(newest.waitForHittable(timeout: 5),
                      "the feed should open showing the newest message")
        XCTAssertFalse(app.descendants(matching: .any)["gram-unread-rule"].exists,
                       "nothing is unread, so there is no unread rule")
    }

    /// With unread messages far above the newest, the feed opens at the first unread: its rule
    /// at the top of the visible feed, just BELOW the floating header (not under it), and the
    /// newest message well off screen. Fourteen read messages newer than g1
    /// (`HERDR_MOCK_GRAM_NEWER`) put the unread g2–g4 more than a screen above the newest.
    func testGramOpensAtTheFirstUnreadMessageBelowTheHeader() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_NEWER": "1"])
        let newest = app.descendants(matching: .any)["gram-bubble-gn14"]
        XCTAssertTrue(newest.exists(within: 10), "the newer messages should load")
        // On a large iPad the list can float over the feed, whose dim takes the touches.
        app.dismissOverlaySidebar()
        let rule = assertOpensAtTheUnreadRule(app, count: 3)
        let header = app.buttons["gram-header-pill"]
        XCTAssertLessThan(rule.frame.minY - header.frame.maxY, 120,
                          "the rule should sit at the top of the visible feed; rule \(rule.frame), header bottom \(header.frame.maxY)")
        let feed = app.scrollViews["gram-feed"]
        XCTAssertFalse(newest.exists && newest.frame.minY < feed.frame.maxY && newest.isHittableOnScreen,
                       "the feed should open at the first unread, not at the newest message")
        attach(app, "gram-opens-at-first-unread")
    }

    /// The feed has opened at its first unread message: the "`count` unread" rule is on screen,
    /// below the floating header's controls and above the bottom of the feed. Returns the rule.
    @discardableResult
    private func assertOpensAtTheUnreadRule(_ app: XCUIApplication, count: Int,
                                            measureFrom start: TimeInterval? = nil,
                                            file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let feed = app.scrollViews["gram-feed"]
        let header = app.buttons["gram-header-pill"]
        let rule = app.descendants(matching: .any)["gram-unread-rule"]
        XCTAssertTrue(rule.exists(within: 10), "the unread rule should draw", file: file, line: line)
        XCTAssertTrue(header.exists(within: 5), "the floating header shows the Gram pill", file: file, line: line)
        XCTAssertEqual(rule.label, "\(count) unread", file: file, line: line)
        let landed = poll(5, every: 0.25) {
            rule.exists && rule.frame.minY >= header.frame.maxY && rule.frame.maxY <= feed.frame.maxY && rule.isHittableOnScreen
        }
        if let start {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            let orientation = XCUIDevice.shared.orientation.rawValue
            let window = app.windows.firstMatch
            let frame = window.exists ? window.frame : nil
            let scrim = app.sidebarScrim
            let exists = scrim.exists
            let ruleFrame = rule.exists ? rule.frame : nil
            let scrimFrame = exists ? scrim.frame : nil
            var ruleCenterInScrim: Int?
            if let ruleFrame, let scrimFrame {
                ruleCenterInScrim = scrimFrame.contains(CGPoint(x: ruleFrame.midX, y: ruleFrame.midY)) ? 1 : 0
            }
            func pt(_ value: CGFloat?) -> Int? { value.map { Int($0.rounded()) } }
            attachMeasurements("gram-unread-layout", [
                "ms": elapsed, "orientation_raw": orientation,
                "window_width_pt": frame.map { Int($0.width.rounded()) },
                "window_height_pt": frame.map { Int($0.height.rounded()) },
                "scrim_exists": exists ? 1 : 0,
                "scrim_hittable": exists ? (scrim.isHittableOnScreen ? 1 : 0) : nil,
                "landed": landed ? 1 : 0,
                "rule_hittable_on_screen": rule.exists ? (rule.isHittableOnScreen ? 1 : 0) : nil,
                "rule_x_pt": pt(ruleFrame?.minX), "rule_y_pt": pt(ruleFrame?.minY),
                "rule_width_pt": pt(ruleFrame?.width), "rule_height_pt": pt(ruleFrame?.height),
                "scrim_x_pt": pt(scrimFrame?.minX), "scrim_y_pt": pt(scrimFrame?.minY),
                "scrim_width_pt": pt(scrimFrame?.width), "scrim_height_pt": pt(scrimFrame?.height),
                "rule_center_in_scrim": ruleCenterInScrim
            ])
        }
        XCTAssertTrue(landed, "the feed should open with the unread rule on screen below the header; rule \(rule.frame), header bottom \(header.frame.maxY), feed \(feed.frame)",
                      file: file, line: line)
        return rule
    }

    /// The search field filters the loaded inbox, and a filter that matches nothing says so
    /// instead of leaving a blank scroll that reads as an empty inbox.
    ///
    /// "Digest" appears in exactly one message (g6, from trend-scout), and "clientloop" is the
    /// sender label of a DIFFERENT message (g2), near the bottom of the feed so it is on screen
    /// before filtering — so one label surviving while the other disappears is a receipt that
    /// rows were filtered, not merely re-laid-out.
    func testGramSearchFiltersTheInbox() {
        let app = launchGram()

        // The sender that should disappear is present before any filter: the pre-state the
        // filter acts on. Without this the later disappearance would prove nothing.
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10),
                      "the newest agent->owner message should render before filtering")

        let field = openSearchField(app)
        field.tap()
        field.typeText("Digest")

        XCTAssertTrue(app.staticTexts["trend-scout"].exists(within: 3),
                      "the matching message should survive the filter")
        XCTAssertTrue(app.staticTexts["clientloop"].gone(within: 5),
                      "a message matching nothing in the search should be filtered out")

        // A filter that matches nothing: the "No matches" state, NOT a blank list.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6))
        field.typeText("zzzz")
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5),
                      "a filter matching no message should say so")

        // Clearing the field restores the full list, back at the newest message: the deletes
        // pass through "z", which matches a short list (the hetzner-1 senders and the zip), and the feed must not be left
        // scrolled to that short list's top, where the restored rows near the bottom are not
        // even laid out. Checked ON SCREEN (hittable), not merely present: the newest bubble
        // (g1, "Great, ship it.") and its neighbour's sender, clientloop. With the iPhone
        // keyboard up the feed is short, so clientloop's label is checked for existence and the
        // newest bubble for being on screen.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5),
                      "clearing the search should bring the filtered-out messages back")
        let newest = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(newest.waitForHittable(timeout: 5),
                       "clearing the search should return the feed to the newest message, on screen")

        // CLOSING must also clear. A hidden field that is still filtering would leave the
        // list silently short with nothing on screen to explain it - the failure mode a
        // dismissible search box invites. Re-filter first so the close has work to undo.
        field.typeText("zzzz")
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5))
        if hasSidebar {
            // The sidebar field stays; its Clear button is the way back.
            app.buttons["Clear search"].firstMatch.tap()
        } else {
            app.buttons["gram-search"].tap()
            XCTAssertFalse(field.exists, "closing should dismiss the field")
        }
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5),
                      "clearing or closing search should restore the unfiltered list")
    }

    /// Owner rule: search fields have no mic (the composer keeps dictation). Neither the Gram
    /// search nor anything beside it offers dictation.
    func testGramSearchFieldHasNoMic() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = openSearchField(app)

        XCTAssertFalse(app.buttons["gram-search-mic"].exists, "the Gram search has no mic")
        XCTAssertFalse(app.buttons["agent-search-mic"].exists, "no search field has a mic")
        // The composer's own Dictate stays (it is far below); none may sit on the field's row.
        let row = field.frame.insetBy(dx: -60, dy: -8)
        let dictate = app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@",
                                                       "Dictate", "Dictate"))
        for mic in dictate.allElementsBoundByIndex where mic.exists {
            XCTAssertFalse(mic.frame.intersects(row), "a Dictate button sits beside the search field")
        }
    }

    /// Read all marks the unread messages read: the count it reports reaches zero. On iPad/Mac
    /// it is the capsule button in the sidebar bar, present only while something is unread; on
    /// iPhone it is in the sheet the header's "Gram ›" pill opens, and its value is the unread
    /// count ("3 unread", empty at zero).
    ///
    /// Fourteen newer messages with seven of them unread (`HERDR_MOCK_GRAM_NEWER=unread`): the
    /// feed opens at the first unread (g4) and the rows on that screen mark themselves read, but
    /// the unread ones further down stay unread, so Read all has them to clear. The mock keeps
    /// what `gram.mark_read` marked, as the daemon does, so the count stays at zero once cleared.
    func testGramReadAllClearsTheUnreadCount() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_NEWER": "unread"])
        let readAll = tapReadAll(app)
        XCTAssertTrue(waitUntilNothingUnread(readAll, timeout: 4),
                      "tapping Read all should drive the unread count to zero")
    }

    /// Opening Gram when all unread messages (`g2`–`g4`) are visible on screen clears the
    /// unread badge/count automatically without tapping Read all (both iPhone and iPad).
    func testVisibleUnreadMessagesAreMarkedReadAutomaticallyWithoutReadAll() {
        let start = hasSidebar ? ProcessInfo.processInfo.systemUptime : nil
        // Leave enough read messages below g2 that opening at the newest cannot show g2–g4.
        let app = hasSidebar
            ? XCUIApplication.launched(mock: "list", environment: ["HERDR_MOCK_GRAM_NEWER": "1"])
            : launchGram()
        let tab = app.buttons["Gram"].firstMatch
        var overlay = false
        if hasSidebar {
            XCTAssertTrue(poll(10, every: 0.25) { tab.exists && tab.value as? String == "3 unread" },
                          "the sidebar should show three unread messages before opening Gram")
            overlay = app.sidebarScrim.exists
            openGramTab(app)
        }
        if overlay {
            // The dim covers the rule. Don't touch the feed or hide the badge to clear it.
            XCTAssertTrue(app.descendants(matching: .any)["gram-unread-rule"].exists(within: 10),
                          "the unread rule should draw behind the sidebar")
        } else {
            assertOpensAtTheUnreadRule(app, count: 3, measureFrom: start)
        }
        XCTAssertTrue(waitUntilUnreadBadgeClears(app, timeout: 6),
                      "visible unread messages should clear the unread count automatically without tapping Read all")
        if hasSidebar {
            XCTAssertTrue(poll(6, every: 0.25) {
                guard tab.exists else { return false }
                let value = tab.value
                return value == nil || value as? String == ""
            }, "visible unread messages should clear the badge on the still-open Gram tab")
        }
        if overlay {
            XCTAssertTrue(app.sidebarScrim.isHittableOnScreen, "the sidebar should remain open until dismissed")
            app.dismissOverlaySidebar()
            assertOpensAtTheUnreadRule(app, count: 3, measureFrom: start)
        }
    }

    /// With `HERDR_MOCK_GRAM_NEWER=unread` (10 unread total: `g4`–`g2` visible at open, 7
    /// newer unread messages below the fold), visible messages mark read while unseen
    /// messages scrolled out of view stay unread until seen or Read all is tapped.
    func testUnseenUnreadMessagesBelowTheFoldStayUnread() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_NEWER": "unread"])
        assertOpensAtTheUnreadRule(app, count: 10)
        if hasSidebar {
            let readAll = app.buttons["Read all"].firstMatch
            XCTAssertTrue(readAll.exists(within: 5),
                          "unseen unread messages below the fold must keep Read all visible")
            // Confirm it does not clear to zero while unseen messages remain off screen.
            XCTAssertFalse(waitForPredicate(NSPredicate(format: "exists == false"), object: readAll, timeout: 2),
                           "off-screen unread messages must not be marked read automatically")
        } else {
            let badge = unreadIndicator(in: app)
            XCTAssertTrue(badge.exists(within: 5),
                          "unseen unread messages below the fold must keep the unread count visible")
            // Visible rows (`g4`–`g2`) should mark read so the count drops below 10, while
            // off-screen rows stay unread (> 0).
            let droppedPartially = poll(5, every: 0.25) {
                guard badge.exists else { return false }
                let label = badge.label
                return label.contains("unread") && label != "10 unread"
            }
            XCTAssertTrue(droppedPartially,
                          "visible unread rows should mark read while unseen rows below the fold stay unread; badge was '\(badge.exists ? badge.label : "gone")'")
            XCTAssertTrue(badge.exists, "off-screen unread messages must keep the unread count above zero")
        }
    }

    /// Returning to a warm/cached Gram inbox (previously loaded with 0 unread) when new unread
    /// messages arrive after a realistic SSH delay must land on the first unread row below the
    /// floating header and mark the visible unread rows read automatically, rather than jumping
    /// past them to the bottom and leaving earlier unread messages unseen.
    func testWarmCachedOpenWithNewUnreadMessagesOpensAtFirstUnreadAndMarksVisibleRead() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_WARM_ARRIVAL": "1"])
        // Visit 1: warms `GramInboxStore` with 0 unread (`g1`–`g10` all read).
        let newestRead = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(newestRead.exists(within: 10), "warm visit 1 should load the read inbox")
        XCTAssertTrue(newestRead.waitForHittable(timeout: 5),
                      "warm visit 1 should land on the newest read message")
        XCTAssertFalse(app.descendants(matching: .any)["gram-unread-rule"].exists,
                       "warm visit 1 has nothing unread")

        // Leave Gram for Agents, then return so `WindowedBottomFeed` mounts immediately on the
        // stale 0-unread store while the live `gram.list` (400 ms delay, 7 new unread) is in flight.
        let agentsTab = app.buttons["Agents"].firstMatch
        XCTAssertTrue(agentsTab.exists(within: 5), "Agents tab should be reachable")
        agentsTab.tap()
        openGramTab(app)

        // Live snapshot arrives with 7 new unread messages (`gn1`..`gn13` odd): the feed must
        // re-open at `gn1` below the floating header (not jump past it to `gn14` at the bottom).
        assertOpensAtTheUnreadRule(app, count: 7)
        if !hasSidebar {
            let badge = unreadIndicator(in: app)
            let droppedPartially = poll(5, every: 0.25) {
                guard badge.exists else { return false }
                let label = badge.label
                return label.contains("unread") && label != "7 unread"
            }
            XCTAssertTrue(droppedPartially,
                          "visible unread rows after a warm/cached open should mark read automatically; badge was '\(badge.exists ? badge.label : "gone")'")
        }
    }

    /// Transient `gram.mark_read` failures on open (e.g. waking from background while SSH
    /// reconnects, combined with failing/backed-off polls) must retry automatically after
    /// cooldown and clear the unread count without tapping Read all.
    func testTransientMarkReadFailureRetriesAutomaticallyWithoutReadAll() {
        let app = launchGram(environment: [
            "HERDR_MOCK_GRAM_MARK_READ_FAIL": "1",
            "HERDR_MOCK_GRAM_LIST_FAIL": "1",
        ])
        assertOpensAtTheUnreadRule(app, count: 3)
        // First mark_read wave fails (3 s cooldown) and later polls fail (30 s backoff), so
        // only the scheduled read-retry clears the visible unread rows within 8 s.
        XCTAssertTrue(waitUntilUnreadBadgeClears(app, timeout: 8),
                      "visible unread messages must retry and clear automatically after a transient mark_read failure without tapping Read all")
    }

    /// When the reader is already sitting at the bottom of the Gram feed (0 unread) and a
    /// burst of new caption+file (MP3) messages arrives via poll without any user scroll, the
    /// feed must settle at the bottom so every arriving row enters view, marks itself read,
    /// and clears the unread badge without scrolling or tapping Read all.
    func testNewCaptionFileMessagesArrivingWhileAtBottomMarkReadWithoutScrolling() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_BOTTOM_ARRIVAL": "1"])
        let initialBottom = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(initialBottom.exists(within: 10), "initial all-read inbox should load")
        XCTAssertTrue(initialBottom.waitForHittable(timeout: 5),
                      "feed should open pinned at the newest read message")
        XCTAssertFalse(app.descendants(matching: .any)["gram-unread-rule"].exists,
                       "nothing is unread on initial open")

        // Without scrolling, wait for the 6 s poll to deliver `gb1`–`gb4` (caption+MP3 cards).
        let newestArrival = app.descendants(matching: .any)["gram-bubble-gb4"]
        XCTAssertTrue(newestArrival.exists(within: 12),
                      "next poll should deliver the new caption+file messages while at the bottom")
        XCTAssertTrue(newestArrival.waitForHittable(timeout: 5),
                      "feed pinned at the bottom must settle onto the newest caption+file arrival without scrolling")
        XCTAssertFalse(app.buttons["gram-new-messages"].exists,
                       "staying pinned at the bottom must not show the New messages pill")
        XCTAssertTrue(waitUntilUnreadBadgeClears(app, timeout: 8),
                      "all visible caption+file arrivals must be marked read and clear the badge without scrolling")
    }

    /// Unread indicator:
    /// iPad/Mac: the sidebar "Read all" button only renders while unread > 0.
    /// iPhone: the header capsule (`gram-unread-count`), which renders only while unread > 0
    /// and carries accessibilityLabel "\(unreadCount) unread".
    private func unreadIndicator(in app: XCUIApplication) -> XCUIElement {
        if hasSidebar {
            return app.buttons["Read all"].firstMatch
        }
        return app.descendants(matching: .any)["gram-unread-count"].firstMatch
    }

    /// Waits for the unread badge/button to disappear without tapping Read all.
    private func waitUntilUnreadBadgeClears(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let indicator = unreadIndicator(in: app)
        return waitForPredicate(NSPredicate(format: "exists == false"), object: indicator, timeout: timeout)
    }

    /// A poll in flight across Read all must not bring the count back: its answer was
    /// computed before the marks landed. `HERDR_MOCK_GRAM_HOLD_POLL` holds a head list
    /// until a second after the first `gram.mark_read`; Refresh, in the same sheet just
    /// above Read all, starts one right before the tap. iPhone only: the sheet holds both.
    func testAPollInFlightDuringReadAllDoesNotBringTheCountBack() throws {
        try XCTSkipIf(hasSidebar, "Refresh and Read all share the iPhone pill's sheet")
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_NEWER": "unread", "HERDR_MOCK_GRAM_HOLD_POLL": "1"])
        let refresh = app.buttons["Refresh"].firstMatch
        let readAll = tapReadAll(app, after: refresh)
        XCTAssertTrue(waitUntilNothingUnread(readAll, timeout: 4),
                      "tapping Read all should drive the unread count to zero")
        // The held list lands a second after the first mark: past it, the count is still zero.
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            XCTAssertTrue(waitUntilNothingUnread(readAll, timeout: 0),
                          "a poll requested before Read all brought the count back: \(readAll.exists ? (readAll.value as? String ?? "") : "Read all is back")")
            // Kept: the interval of a hold window in which the count must NOT come back.
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Waits for the mock inbox, opens Read all (iPhone: in the pill's sheet), checks it has
    /// a count to clear, taps `first` if given (a button beside it), then taps Read all once.
    private func tapReadAll(_ app: XCUIApplication, after first: XCUIElement? = nil) -> XCUIElement {
        XCTAssertTrue(app.descendants(matching: .any)["gram-bubble-gn14"].exists(within: 10),
                      "the Gram page should load the mock inbox")
        let readAll = app.buttons["Read all"].firstMatch
        if !hasSidebar {
            let pill = app.buttons["gram-header-pill"]
            XCTAssertTrue(pill.exists(within: 5), "the header should show the Gram pill")
            XCTAssertEqual(pill.label, "Gram")
            pill.tap()
        }
        // The count is there to clear: iPhone's value names it, iPad's button shows only then.
        let pending = hasSidebar
            ? NSPredicate(format: "exists == true")
            : NSPredicate(format: "exists == true AND value CONTAINS %@", "unread")
        XCTAssertTrue(waitForPredicate(pending, object: readAll, timeout: 5),
                      "Read all should offer unread messages to clear; says \(readAll.exists ? (readAll.value as? String ?? "") : "nothing")")
        if let first {
            XCTAssertTrue(first.isHittableOnScreen, "\(first) should sit beside Read all")
            first.tap()
        }
        readAll.tap()
        return readAll
    }

    /// iPhone: with Saved showing, the header pill says so ("Saved ›", spoken "Saved"); back
    /// on the inbox it reads "Gram" again. iPad/Mac show Saved as the sidebar's selected row.
    func testGramHeaderPillNamesSavedOnIPhone() throws {
        try XCTSkipIf(hasSidebar, "iPad/Mac name the Saved section in the sidebar")
        let app = launchGram()
        let pill = app.buttons["gram-header-pill"]
        XCTAssertTrue(pill.exists(within: 10), "the header should show the Gram pill")
        XCTAssertEqual(pill.label, "Gram")

        let savedToggle = app.buttons["gram-saved-toggle"]
        XCTAssertTrue(savedToggle.exists(within: 5))
        savedToggle.tap()
        XCTAssertTrue(app.staticTexts["No saved messages yet"].exists(within: 5),
                      "the bookmark toggle should show the (empty) Saved list")
        XCTAssertEqual(pill.label, "Saved", "the pill should name the Saved list")
        XCTAssertTrue(pill.staticTexts["Saved"].exists, "the pill should read \"Saved ›\"")

        savedToggle.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5))
        XCTAssertEqual(pill.label, "Gram", "back on the inbox the pill reads Gram again")
    }

    /// Paging: the first page (`HERDR_MOCK_GRAM_PAGED`, MockTransport.gramPagedList) has more
    /// behind it. Opening lands on the newest message; reaching the top fetches exactly ONE
    /// older page (24 rows, go1 newest to go24 oldest, more than a screen), and the message that
    /// was on top before (g9, "Picked up the deploy ticket.") stays on screen rather than being
    /// pushed down by the rows inserted above it. The mock has a third page behind go24, so a
    /// chained fetch would show as a count past 36. (A first page that fits the screen, as it
    /// may on a large iPad, shows the top on open, so its fetch then is the reader's too.)
    func testGramScrollingToTheTopLoadsOneOlderPage() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])

        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
        XCTAssertTrue(app.staticTexts["Great, ship it."].exists(within: 5),
                      "the first page should load")
        func label(_ prefix: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        }
        // The loaded-message count rides on the feed's message stack (`gram-feed-messages`).
        let messages = app.otherElements["gram-feed-messages"]
        XCTAssertTrue(messages.exists(within: 5), "the feed should report its message count")
        if !hasSidebar {
            // The phone's first page overfills the screen: opening fetches nothing.
            XCTAssertTrue(waitForCount(messages, 12, timeout: 2), "opening should not load an older page; feed says \(messages.value ?? "nil")")
        }

        // Scroll up only until the page lands, so the swipes themselves cannot reach the top
        // of the NEW page and ask for the next one.
        var paged = waitForCount(messages, 36, timeout: 2)
        for _ in 0..<8 where !paged {
            feed.swipeDown(velocity: .slow)
            paged = waitForCount(messages, 36, timeout: 3)
        }
        XCTAssertTrue(paged, "reaching the top should load the older page (12 + 24 messages); feed says \(messages.value ?? "nil")")

        let previousTop = label("Picked up the deploy ticket.")
        waitForPlaceRestored(app, at: "g9")
        XCTAssertTrue(previousTop.exists(within: 3) && previousTop.isHittableOnScreen,
                      "the message that was on top should stay on screen after the older page lands")

        // Kept: let a chained fetch, if any, land: the count must stay at exactly one page.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(messages.value as? String, "36 messages", "exactly one older page should load")

        // The page's oldest message is at its top (reaching it may fetch the next page: the
        // reader is at the top again).
        let olderOldest = label("Older page: release planning starts here.")
        for _ in 0..<10 where !olderOldest.isHittableOnScreen { feed.swipeDown(velocity: .slow) }
        XCTAssertTrue(olderOldest.isHittableOnScreen, "the older page's oldest message should appear")
    }

    /// The feed draws only the newest window of the loaded messages (paging keeps adding to
    /// what is loaded). Reaching the top reveals the older LOADED ones first, without asking
    /// the daemon for another page. A 6-message window over the 12-message first page. iPhone
    /// only: an iPad screen fits the 6 rows, so the sentinel is on screen at once and reveals
    /// them before anything can be observed (the same code path, correctly).
    func testOlderLoadedMessagesAreRevealedWithoutFetching() throws {
        try XCTSkipIf(hasSidebar, "the window fits the iPad screen: revealed at once")
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1", "HERDR_GRAM_RENDER_WINDOW": "6"])
        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
        XCTAssertTrue(app.staticTexts["Great, ship it."].exists(within: 5),
                      "the first page should load")
        let messages = app.otherElements["gram-feed-messages"]
        XCTAssertTrue(messages.exists(within: 5))
        XCTAssertEqual(messages.value as? String, "12 messages", "one page is loaded")
        let oldest = app.descendants(matching: .any)["gram-bubble-g9"]
        XCTAssertFalse(oldest.exists, "the oldest loaded message is outside the drawn window")

        for _ in 0..<8 where !oldest.exists { feed.swipeDown(velocity: .slow); _ = oldest.exists(within: 1) }
        XCTAssertTrue(oldest.exists(within: 3), "reaching the top should draw the older loaded messages")
        // Kept: the revealed rows push the sentinel off screen again: no fetch. Wait past the anchor
        // restore (up to ~0.7 s) and the mock's round trip, so a page fetched after the reveal
        // would have landed.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(messages.value as? String, "12 messages", "revealing loaded rows fetches no page")
    }

    /// iPhone: Gram is a persistent tab, so leaving it and coming back keeps the feed's layout
    /// exactly as it was. Leaving clears what the feed knows is on screen; coming back must
    /// re-learn it without the reader scrolling, or the initial scroll never finishes and the
    /// top sentinel never fetches (nor do rows mark read or new messages follow). After the
    /// round trip, reaching the top loads exactly one older page, as on first open. Nothing
    /// unread (`HERDR_MOCK_GRAM_READ`), so both openings are at the newest message: with unread
    /// messages the first opening is at the first of them, and the rows read there change
    /// where the second one opens.
    func testGramStillPagesAfterATabRoundTrip() throws {
        try XCTSkipIf(hasSidebar, "iPad/Mac show Gram in the split view, not a tab")
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1", "HERDR_MOCK_GRAM_READ": "1"])

        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
        let messages = app.otherElements["gram-feed-messages"]
        XCTAssertTrue(messages.exists(within: 5), "the feed should report its message count")
        XCTAssertTrue(waitForCount(messages, 12, timeout: 5), "the first page only; feed says \(messages.value ?? "nil")")
        let newest = app.staticTexts["Great, ship it."]
        XCTAssertTrue(newest.exists(within: 5) && newest.isHittableOnScreen,
                      "the feed opens at the newest message")

        let tabs = app.tabBars.firstMatch
        let agentsTab = tabs.buttons["Agents"]
        XCTAssertTrue(agentsTab.exists(within: 5))
        agentsTab.tap()
        XCTAssertTrue(newest.gone(within: 5) || !newest.isHittableOnScreen,
                      "the Agents tab should cover Gram")
        let gramTab = tabs.buttons["Gram"]
        XCTAssertTrue(gramTab.exists(within: 5))
        gramTab.tap()
        XCTAssertTrue(newest.exists(within: 5) && newest.isHittableOnScreen,
                      "back on Gram, the feed is still at the newest message")
        XCTAssertTrue(waitForCount(messages, 12, timeout: 2), "coming back loads nothing; feed says \(messages.value ?? "nil")")

        var paged = waitForCount(messages, 36, timeout: 2)
        for _ in 0..<8 where !paged {
            feed.swipeDown(velocity: .slow)
            paged = waitForCount(messages, 36, timeout: 3)
        }
        XCTAssertTrue(paged, "after a tab round trip, reaching the top should still load the older page; feed says \(messages.value ?? "nil")")
        let previousTop = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Picked up the deploy ticket.")).firstMatch
        waitForPlaceRestored(app, at: "g9")
        XCTAssertTrue(previousTop.exists(within: 3) && previousTop.isHittableOnScreen,
                      "the message that was on top should stay on screen after the older page lands")
        // Kept: let a chained fetch, if any, land: the count must stay at exactly one page.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(messages.value as? String, "36 messages", "exactly one older page should load")
    }

    /// An older page that lands while the feed still glides or bounces from the reader's flick to
    /// the top puts the previously-top message back at the top once the feed stops. The restore's
    /// jumps made during that motion were carried away by it, and it gave up "unsettled" with the
    /// reader on the new page (about three flicks in four on a simulator). Three fresh flicks,
    /// each in its own launch since a launch loads that older page once: all must settle.
    /// iPhone only: the 12-row first page must need scrolling to reach the top, and an iPad or
    /// Mac feed shows it whole, so it pages on opening, before any flick.
    func testOlderPageLandingMidGlideKeepsTheReadersPlace() throws {
        try XCTSkipIf(hasSidebar, "the first page fits the iPad screen: it pages on opening")
        var receipts: [String] = []
        for _ in 0..<3 {
            let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1", "HERDR_MOCK_GRAM_READ": "1"])
            let feed = app.scrollViews["gram-feed"]
            XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
            let messages = app.otherElements["gram-feed-messages"]
            XCTAssertTrue(waitForCount(messages, 12, timeout: 5), "the first page only; feed says \(messages.value ?? "nil")")
            // Drags toward the top that let go at speed, so the feed glides on after each.
            var paged = false
            for _ in 0..<8 where !paged {
                let start = feed.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                let end = feed.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0)
                paged = waitForCount(messages, 36, timeout: 2)
            }
            XCTAssertTrue(paged, "reaching the top should load the older page; feed says \(messages.value ?? "nil")")
            receipts.append(pollLabel(app, "gram-feed-anchor", "the feed should finish restoring the reader's place",
                                      timeout: 15) { $0.hasSuffix(" g9") && !$0.hasPrefix("restoring") })
        }
        XCTAssertEqual(receipts, Array(repeating: "settled g9", count: 3),
                       "every flick's place restore should land on the previously-top message")
    }

    /// Tapping the selected Gram tab again goes to the NEWEST message, at the bottom of this
    /// oldest-first feed, as the feed's own "follow newest" does; not to the OLDEST at the top
    /// (the system's scroll-to-top on a tab re-tap did that on iPhone), and not to the first
    /// unread message, where the feed opens. Read up into the older page first, so the newest
    /// is well off screen. iPad's section bar does the same.
    func testTappingTheSelectedGramTabGoesToTheNewestMessage() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])
        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
        func onScreen(_ element: XCUIElement) -> Bool {
            guard element.exists else { return false }
            let frame = element.frame
            guard !frame.isEmpty, frame.minY >= feed.frame.minY, frame.maxY <= feed.frame.maxY else { return false }
            return element.isHittableOnScreen
        }
        let newest = app.staticTexts["Great, ship it."]
        XCTAssertTrue(newest.exists(within: 5), "the newest message should be laid out")
        // g2–g4 are unread: the feed opens at them (this asserted the newest before, 2026-10-29).
        assertOpensAtTheUnreadRule(app, count: 3)

        // Up to the older page's oldest message (reaching the top fetched that page).
        let olderOldest = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Older page: release planning starts here.")).firstMatch
        for _ in 0..<16 where !onScreen(olderOldest) { feed.swipeDown(velocity: .slow) }
        XCTAssertTrue(onScreen(olderOldest), "the older page's oldest message should be on screen")
        // Kept: let a fetch from reaching that top land, so it cannot move the feed after the
        // tap; whether one comes at all is not known here, so there is no count to wait on.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(onScreen(newest), "the newest message is off screen at the top")

        // The tab bar's Gram on iPhone, not the first "Gram" button: on iOS 27 that is the
        // page's "Gram ›" pill, which opens its sheet instead.
        (hasSidebar ? app.buttons["Gram"].firstMatch : app.tabBars.firstMatch.buttons["Gram"]).tap()
        XCTAssertTrue(poll(5, every: 0.25) { onScreen(newest) },
                      "tapping the selected Gram tab should go to the newest message")
        // Kept: past any late scroll (the system's to the top would land after ours); a
        // negative check that the feed does NOT move away.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(onScreen(newest), "the feed should stay at the newest message")
        XCTAssertFalse(olderOldest.isHittableOnScreen, "the feed should not be at the oldest messages")
    }

    // MARK: - Render budget

    /// Scrolling a feed of pictures re-renders only the rows that change. Twelve image messages
    /// (`HERDR_MOCK_GRAM_IMAGES`), each under a three-line text, 36 rows in all. A picture
    /// coming on or off screen re-renders its own row (and its preview landing, once); with
    /// the on-screen set held by the PAGE, every such change re-rendered every row. Six
    /// swipes carry a dozen pictures across the edges: about 30-60 row renders now, and well
    /// over 800 (two dozen crossings x 34 rows, plus a page render per prefetch) before.
    func testScrollingPicturesStaysWithinARowRenderBudget() throws {
        // Nothing unread (`HERDR_MOCK_GRAM_READ`): the feed opens at the newest picture.
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_IMAGES": "12", "HERDR_MOCK_GRAM_READ": "1"]
            .merging(XCUIApplication.comparesViewsAtOnce) { _, new in new })
        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
        let newest = app.descendants(matching: .any)["gram-bubble-gt12"]
        XCTAssertTrue(newest.exists(within: 10) && newest.isHittableOnScreen, "the feed opens at the newest message")
        // Let the opening settle: the landing, the pictures on screen fetching and decoding.
        let probe = RowRenderProbe(app, "gram-row-renders")
        let before = try probe.settledRows()
        // Kept: the pauses pace the swipes so each one's pictures cross the edges as a reader's would.
        for _ in 0..<3 { feed.swipeDown(); Thread.sleep(forTimeInterval: 0.6) }
        for _ in 0..<3 { feed.swipeUp(); Thread.sleep(forTimeInterval: 0.6) }
        // Kept: the window in which trailing renders land before they are counted against the budget.
        Thread.sleep(forTimeInterval: 2)
        let spent = try probe.rows(since: before)
        XCTAssertGreaterThan(spent, 0, "pictures crossing the screen re-render their own rows")
        XCTAssertLessThan(spent, 150, "scrolling should re-render only the rows that change; spent \(spent)")
    }

    /// Typing re-renders the composer alone: neither the page nor its rows. With the draft in
    /// the page's own state each of the ten keystrokes re-rendered the page, and in about one
    /// fresh start in fifty every row with it, past the rows' `.equatable()` (#1496).
    func testTypingInTheComposerDoesNotReRenderTheRows() throws {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        // The keyboard is up and the feed has settled under it: the render count holds still.
        let probe = RowRenderProbe(app, "gram-row-renders")
        let before = try probe.settledRows()
        let pagesBefore = try probe.pages()
        field.typeText("abcdefghij")
        // Kept: the window in which a re-render from typing would land; none may.
        Thread.sleep(forTimeInterval: 1.5)
        let pages = try probe.pages(since: pagesBefore)
        XCTAssertLessThanOrEqual(pages, 3, "typing should not re-render the Gram page; it did \(pages) times")
        let spent = try probe.rows(since: before)
        XCTAssertLessThanOrEqual(spent, 5, "typing should not re-render the feed's rows; spent \(spent)")
    }

    // MARK: - Saved paging

    /// Saved reads like the inbox: oldest at the top, opening at the NEWEST saved message,
    /// drawing only the newest window, and revealing older saved ones when the reader reaches
    /// the top, keeping their place. 30 saved (`HERDR_MOCK_GRAM_SAVED`, gs1 oldest) under a
    /// 20-message window: gs11...gs30 drawn at first.
    func testSavedOpensAtTheNewestAndRevealsOlderOnesAtTheTop() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_SAVED": "30", "HERDR_GRAM_RENDER_WINDOW": "20"])
        let toggle = app.buttons["gram-saved-toggle"]
        XCTAssertTrue(toggle.exists(within: 10))
        toggle.tap()
        let feed = app.scrollViews["gram-saved-feed"]
        XCTAssertTrue(feed.exists(within: 5), "the Saved feed should show")
        let newest = app.descendants(matching: .any)["gram-saved-gs30"]
        XCTAssertTrue(newest.waitForHittable(timeout: 5),
                       "Saved should open at the newest saved message, on screen")
        let drawn = app.otherElements["gram-saved-messages"]
        XCTAssertTrue(drawn.exists(within: 5))
        XCTAssertEqual(drawn.value as? String, "20 of 30 saved", "only the newest window is drawn")
        XCTAssertFalse(app.descendants(matching: .any)["gram-saved-gs10"].exists,
                       "a saved message older than the window is not drawn until the reader scrolls up")
        XCTAssertFalse(app.descendants(matching: .any)["gram-saved-gs1"].exists, "the oldest is not drawn")

        func waitForDrawn(_ value: String, timeout: TimeInterval) -> Bool {
            let shown = NSPredicate(format: "value == %@", value)
            return waitForPredicate(shown, object: drawn, timeout: timeout)
        }
        var revealed = false
        for _ in 0..<12 where !revealed {
            feed.swipeDown(velocity: .slow)
            revealed = waitForDrawn("30 of 30 saved", timeout: 1.5)
        }
        XCTAssertTrue(revealed, "reaching the top should draw the older saved messages; says \(drawn.value ?? "nil")")
        let previousTop = app.descendants(matching: .any)["gram-saved-gs11"]
        XCTAssertTrue(previousTop.exists(within: 3) && previousTop.isHittableOnScreen,
                      "the saved message that was on top should stay on screen after the reveal")
        let oldest = app.descendants(matching: .any)["gram-saved-gs1"]
        for _ in 0..<10 where !oldest.isHittableOnScreen { feed.swipeDown(velocity: .slow) }
        XCTAssertTrue(oldest.isHittableOnScreen, "scrolling up reaches the oldest saved message")
    }

    // MARK: - Search paging

    /// The DEBUG `gram-list-pages` probe: how many older pages (`before_id`) the paged mock
    /// answered (its label; polled every 250 ms).
    private func listPages(_ app: XCUIApplication) -> Int {
        let probe = app.descendants(matching: .any)["gram-list-pages"].firstMatch
        XCTAssertTrue(probe.exists(within: 5), "the DEBUG list-pages probe should be present")
        return Int(probe.label) ?? -1
    }

    /// The match can appear before the next 250 ms update of the page count.
    private func assertOlderPageLoaded(_ app: XCUIApplication, since before: Int,
                                       file: StaticString = #filePath, line: UInt = #line) {
        pollLabel(app, "gram-list-pages", "expected more than \(before) older pages",
                  timeout: 5, file: file, line: line) { label in
            guard before >= 0, let count = Int(label) else { return false }
            return count > before
        }
    }

    /// The list-pages count once the opening's fetch has landed: iPad/Mac load one older page
    /// on open (the first page fits), iPhone none; then two reads 0.6 s apart agree.
    private func settledListPages(_ app: XCUIApplication, timeout: TimeInterval = 10) -> Int {
        let opening = hasSidebar ? 1 : 0
        return waitForStable(timeout: timeout, interval: 0.6, accept: { $0 >= opening }) { listPages(app) }.value
    }

    /// A search covers the loaded messages and fetches nothing by itself: "Digest" matches g6
    /// on the first page, so no older page is requested (the removed whole-store walk asked
    /// for every page), even though older history is available.
    func testSearchMatchingRecentMessagesFetchesNoOlderPage() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])
        XCTAssertTrue(app.staticTexts["Great, ship it."].exists(within: 10), "the feed opens")
        // iPad/Mac: the first page fits, so opening loads one older page. Let that land first.
        let before = settledListPages(app)
        let field = openSearchField(app)
        field.tap()
        field.typeText("Digest")
        XCTAssertTrue(app.staticTexts["trend-scout"].exists(within: 5), "the match shows")
        // Kept: a negative window in which an unasked-for fetch would land.
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(listPages(app), before, "a search must not fetch older pages the reader did not ask for")
    }

    /// Reaching the top of a search's results searches older pages until a NEW match lands,
    /// keeping the reader's place. "vetrina" matches 6 rows of the first page (and every row
    /// of the older ones), more than a screen. iPhone holds the first page alone, so the
    /// older match is go1; iPad/Mac loaded the second page on open, so it is gx1, the last.
    func testReachingTheTopOfSearchResultsFindsOlderMatches() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])
        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(app.staticTexts["Great, ship it."].exists(within: 10), "the feed opens")
        let pagesBefore = settledListPages(app)
        let field = openSearchField(app)
        field.tap()
        field.typeText("vetrina")
        let matches = app.otherElements["gram-feed-messages"]
        XCTAssertTrue(matches.exists(within: 5))
        // Kept: a negative window in which a fetch from typing would land.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(listPages(app), pagesBefore, "typing the query fetches nothing")
        let shown = matches.value as? String ?? ""
        let older = app.descendants(matching: .any)[shown == "6 messages" ? "gram-bubble-go1" : "gram-bubble-gx1"]
        XCTAssertFalse(older.exists, "the older match is not loaded yet; feed says \(shown)")

        for _ in 0..<10 where !older.exists {
            feed.swipeDown(velocity: .slow)
            _ = older.exists(within: 2)
        }
        XCTAssertTrue(older.exists, "reaching the top of the results should fetch older pages until a match lands")
        assertOlderPageLoaded(app, since: pagesBefore)
        XCTAssertNotEqual(matches.value as? String, shown, "more matches are shown")
    }

    /// No loaded message matches, but older history exists: the empty state says the search
    /// covered the recent messages and offers the older ones. "kickoff" is only in gx1, the
    /// last page; the button fetches (at most five pages) until it lands. With the whole
    /// history loaded, a query matching nothing is plain "No matches".
    func testNoRecentMatchesOffersToSearchOlderMessages() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])
        XCTAssertTrue(app.staticTexts["Great, ship it."].exists(within: 10), "the feed opens")
        let pagesBefore = settledListPages(app)
        let field = openSearchField(app)
        field.tap()
        field.typeText("kickoff")
        XCTAssertTrue(app.staticTexts["No matches in recent messages"].exists(within: 5),
                      "no loaded match, older history left: say what was searched")
        // Kept: a negative window in which a fetch by the empty state would land.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(listPages(app), pagesBefore, "the empty state fetches nothing by itself")
        let searchOlder = app.buttons["gram-search-older"]
        XCTAssertTrue(searchOlder.exists(within: 3))
        searchOlder.tap()
        let match = app.descendants(matching: .any)["gram-bubble-gx1"]
        XCTAssertTrue(match.exists(within: 10), "Search older messages should find the older match")
        assertOlderPageLoaded(app, since: pagesBefore)

        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7))
        field.typeText("zzzz")
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5),
                      "with every page loaded, no match is the whole answer")
        XCTAssertFalse(app.buttons["gram-search-older"].exists, "and there is nothing older to search")
    }

    /// vetrina's report runs to 11 lines, past the 8-line fold, so it ends in "…" with a
    /// separate "Read more" line; tapping it shows the whole message (the bubble grows) and the
    /// line becomes "Show less", which folds it back.
    func testReadMoreExpandsALongMessageAndShowLessFoldsIt() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))

        let readMore = app.buttons["gram-read-more"].firstMatch
        let showLess = app.buttons["gram-show-less"].firstMatch
        // The report exists below the viewport before the feed scrolls to the first unread
        // message. Swiping down here can move it farther away or interrupt that opening scroll.
        XCTAssertTrue(readMore.waitForHittable(timeout: 5), "Read more should be reachable on the first unread report")
        XCTAssertFalse(showLess.exists, "a folded report offers Read more, not Show less")

        // The report is exposed ONCE: the fold measures it with hidden copies, which must
        // not reach VoiceOver (they did once, and read the report three times).
        let prose = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Deployed."))
        XCTAssertEqual(prose.count, 1, "VoiceOver should meet the report once")
        let bubble = app.descendants(matching: .any)["gram-bubble-g4"]
        XCTAssertTrue(bubble.exists, "the folded report's bubble should be on screen")
        let folded = bubble.frame

        readMore.tap()
        XCTAssertTrue(showLess.exists(within: 3), "an expanded message offers Show less")
        XCTAssertFalse(readMore.exists, "an expanded message has no Read more")
        // The bubble grows into the expanded layout; wait for it, then judge it below.
        _ = poll(5, every: 0.1) { bubble.frame.height >= folded.height + 3 * 20 - 4 }
        // Three more 20 pt lines (the 15/20 body): the whole report, all 11 lines.
        XCTAssertGreaterThanOrEqual(bubble.frame.height, folded.height + 3 * 20 - 4,
                                    "the expanded report should show all 11 lines")
        // Like Messages, the bubble hugs its widest line, so it may widen; never narrower.
        XCTAssertGreaterThanOrEqual(bubble.frame.width, folded.width - 1, "expanding never narrows the bubble")

        attach(app, "gram-read-more-expanded")

        for _ in 0..<3 where !showLess.isHittableOnScreen { app.swipeDown() }
        showLess.tap()
        XCTAssertTrue(readMore.exists(within: 3), "Show less folds the report back to Read more")
        XCTAssertFalse(showLess.exists, "a folded report has no Show less")
        _ = poll(5, every: 0.1) { abs(bubble.frame.height - folded.height) <= 2 }
        XCTAssertEqual(bubble.frame.height, folded.height, accuracy: 2, "Show less folds back to 8 lines")
    }

    /// The label of the DEBUG `gram-post-calls` probe once it contains `expected`: the mock's
    /// recorded `gram.post` calls, one `to=<name|queue> text=<text>` per line ("none" before
    /// any). The label, not the value: on the iPhone tab the value reads the tab's badge.
    private func waitForPostCall(_ app: XCUIApplication, containing expected: String) -> String {
        let probe = app.descendants(matching: .any)["gram-post-calls"].firstMatch
        XCTAssertTrue(probe.exists(within: 5), "the DEBUG post probe should be present")
        let recorded = NSPredicate(format: "label CONTAINS %@", expected)
        let landed = waitForPredicate(recorded, object: probe, timeout: 5)
        XCTAssertTrue(landed, "the mock should record \"\(expected)\"; probe says \(probe.label)")
        return probe.label
    }

    /// Mock D: typing "@" lists the agents seen in Gram above the composer, typing narrows the
    /// list, and picking one puts "@vetrina " in the field. Sending posts to vetrina alone,
    /// with the leading mention taken off the text.
    func testAtMentionPicksAnAgentAndSendsToItAlone() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()

        let list = app.descendants(matching: .any)["gram-mention-list"]
        XCTAssertFalse(list.exists, "no list before an @")
        field.typeText("@")
        XCTAssertTrue(list.exists(within: 3), "typing @ lists the agents")
        XCTAssertTrue(app.staticTexts["Send to one agent"].exists, "the list says what picking does")
        XCTAssertTrue(app.staticTexts["Without @: shared queue."].exists,
                      "the list reminds that no @ means the shared queue")
        let vetrina = app.buttons["gram-mention-vetrina"]
        // Two agents are called clientloop: the local one (sender ID "clientloop") and the one
        // relayed from hetzner-1. Both are listed, each under its own sender ID.
        let clientloop = app.buttons["gram-mention-clientloop"]
        let relayedClientloop = app.buttons["gram-mention-\(Self.relayedClientloop)"]
        XCTAssertTrue(vetrina.exists, "vetrina has messaged in Gram, so it is listed")
        XCTAssertTrue(clientloop.exists, "the local clientloop has messaged in Gram, so it is listed")
        XCTAssertTrue(relayedClientloop.exists, "the relayed clientloop is listed too, not merged into the local one")

        field.typeText("vet")
        XCTAssertTrue(clientloop.gone(within: 3), "\"vet\" filters clientloop out")
        XCTAssertTrue(vetrina.exists, "\"vet\" keeps vetrina")

        vetrina.tap()
        XCTAssertTrue(list.gone(within: 3), "picking an agent closes the list")
        XCTAssertEqual(field.value as? String, "@vetrina ", "picking completes the mention")

        field.typeText("Ship the drop")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3) && send.isEnabled)
        send.tap()

        let calls = waitForPostCall(app, containing: "to=vetrina text=Ship the drop")
        XCTAssertFalse(calls.contains("@vetrina"), "the leading mention is not part of the text")
        XCTAssertFalse(calls.contains("to=queue"), "a mention never also posts to the queue")
    }

    /// The relayed clientloop's full sender ID in the mock (g2); the local one's is "clientloop".
    private static let relayedClientloop = "4b1e9c0d7a2f48e6b3c5d8f01a6e2b97/clientloop"

    /// "@vetrina " with nothing after it has no message: Send shows but stays disabled.
    func testAMentionWithNoMessageCannotBeSent() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("@vet")
        let vetrina = app.buttons["gram-mention-vetrina"]
        XCTAssertTrue(vetrina.exists(within: 3))
        vetrina.tap()
        XCTAssertEqual(field.value as? String, "@vetrina ")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3), "a mention is content: send takes the saved-prompts place")
        XCTAssertFalse(send.isEnabled, "a mention alone has no message to send")
    }

    /// Two agents share the name clientloop. Typed, the name picks neither and Send stays off;
    /// picking the relayed one from the list sends to its full sender ID, never the local one.
    func testASharedNameSendsToTheAgentPicked() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        // No space after the name, so autocorrect has nothing to act on.
        field.typeText("@clientloop")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3))
        XCTAssertFalse(send.isEnabled, "a typed name two agents share picks neither")

        let relayed = app.buttons["gram-mention-\(Self.relayedClientloop)"]
        XCTAssertTrue(relayed.exists(within: 3), "the list offers both clientloops")
        XCTAssertTrue(app.buttons["gram-mention-clientloop"].exists)
        XCTAssertTrue(relayed.label.contains("clientloop · hetzner-1"),
                      "a shared name is told apart by its machine; row reads \(relayed.label)")
        relayed.tap()
        XCTAssertEqual(field.value as? String, "@clientloop ")
        field.typeText("deploy?")
        XCTAssertTrue(send.isEnabled)
        send.tap()

        let calls = waitForPostCall(app, containing: "to=\(Self.relayedClientloop) text=deploy?")
        XCTAssertFalse(calls.contains("to=clientloop "), "the local clientloop must not get it")
    }

    /// The agents sheet addresses the exact agent: its relayed clientloop row sends to that
    /// agent's full sender ID, though a local agent has the same name.
    func testTheAgentsSheetSendsToTheExactAgent() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("Status please")

        let pill = app.buttons["gram-header-pill"]
        XCTAssertTrue(pill.exists(within: 5))
        pill.tap()
        let row = app.buttons["gram-recipient-\(Self.relayedClientloop)"]
        XCTAssertTrue(row.exists(within: 5), "the sheet lists the relayed clientloop by its sender ID")
        row.tap()
        XCTAssertTrue(row.gone(within: 5), "choosing an agent closes the sheet")
        XCTAssertEqual(field.value as? String, "@clientloop Status please",
                       "the sheet puts the agent's mention at the start")

        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3) && send.isEnabled)
        send.tap()
        _ = waitForPostCall(app, containing: "to=\(Self.relayedClientloop) text=Status please")
    }

    /// Every live agent on the board can be written to, not only those that wrote in Gram:
    /// jarvis is on the mock board but has never sent a gram. The archived huurjacht and the
    /// federated agent of a degraded peer (which `gram.post` would refuse) stay off the list.
    func testAnAgentThatNeverWroteCanBeAddressed() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("@")
        let list = app.descendants(matching: .any)["gram-mention-list"]
        XCTAssertTrue(list.exists(within: 3), "typing @ lists the agents")
        let jarvis = app.buttons["gram-mention-jarvis"]
        XCTAssertTrue(jarvis.exists(within: 5), "a board agent with no grams is offered")
        XCTAssertFalse(app.buttons["gram-mention-huurjacht"].exists, "an archived agent is not offered")
        XCTAssertFalse(app.buttons["gram-mention-mcb-air"].exists, "a degraded peer's agent is not offered")

        field.typeText("ja")
        XCTAssertTrue(jarvis.exists(within: 3))
        jarvis.tap()
        XCTAssertTrue(list.gone(within: 3), "picking an agent closes the list")
        XCTAssertEqual(field.value as? String, "@jarvis ", "picking completes the mention")

        field.typeText("Run the tests")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3) && send.isEnabled)
        send.tap()
        _ = waitForPostCall(app, containing: "to=jarvis text=Run the tests")
    }

    /// A leading @name that names no agent in Gram is never sent to the shared queue: Send
    /// stays off and the composer says why.
    func testAnUnknownLeadingMentionBlocksSend() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        // No space after the name, so autocorrect has nothing to act on.
        field.typeText("@nobody")
        let hint = app.staticTexts["gram-composer-hint"]
        XCTAssertTrue(hint.exists(within: 3), "the composer says why it cannot send")
        XCTAssertEqual(hint.label, "No agent called @nobody in Gram")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3))
        XCTAssertFalse(send.isEnabled, "an @name matching no agent must not fall back to the queue")
    }

    /// No "@" in the text: the post goes to the shared queue, text unchanged.
    func testSendingWithoutAMentionPostsToTheQueue() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("Please review the docs")
        XCTAssertFalse(app.descendants(matching: .any)["gram-mention-list"].exists,
                       "no @, no agent list")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3))
        send.tap()
        _ = waitForPostCall(app, containing: "to=queue text=Please review the docs")
    }

    /// herdrup#455: a file whose post failed keeps its upload, so the one-tap retry posts the
    /// same bytes again instead of uploading them again (the terminal and guest composers
    /// already resumed; the Gram composer re-uploaded everything unsent).
    func testARetriedAttachmentPostsTheUploadItAlreadyHas() {
        let app = launchGram(environment: ["HERDR_MOCK_PICKED_FILE": "1", "HERDR_MOCK_GRAM_POST_FAIL": "1"])
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let paperclip = app.buttons["gram-attach-button"]
        XCTAssertTrue(paperclip.exists(within: 5))
        paperclip.tap()
        let file = app.buttons["composer-attach-file"]
        XCTAssertTrue(file.exists(within: 5), "the paperclip should open the attach sheet")
        file.tap()
        let chip = app.descendants(matching: .any)["gram-attachment"].firstMatch
        XCTAssertTrue(chip.exists(within: 10), "the picked file should stage a chip")
        XCTAssertTrue(chip.staticTexts["picked-notes.txt"].exists, "the staged chip should name the picked file")
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("Notes attached")
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(send.exists(within: 3))
        send.tap()

        _ = waitForPostCall(app, containing: "text=Notes attached file=picked-notes.txt@")
        XCTAssertTrue(app.staticTexts["The gram store is busy."].exists(within: 5),
                      "the refused post should say why")
        XCTAssertTrue(chip.exists, "the unsent file stays staged for the retry")

        send.tap()
        let probe = app.descendants(matching: .any)["gram-post-calls"].firstMatch
        let retried = NSPredicate(format: "label MATCHES %@", "(?s).*file=.*file=.*")
        XCTAssertTrue(waitForPredicate(retried, object: probe, timeout: 10),
                      "the retry should post again; probe says \(probe.label)")
        let uploads = probe.label.components(separatedBy: "\n")
            .compactMap { $0.components(separatedBy: " file=").dropFirst().first }
        XCTAssertEqual(uploads.count, 2, "\(probe.label)")
        XCTAssertEqual(uploads.first, uploads.last, "the retry posts the upload it already has: \(uploads)")
        // herdrup#987: when the chip stays, say whether the retry was refused again (the busy
        // notice still up) or posted and the strip kept it, and what the probe logged.
        let left = poll(10, every: 0.25) { !chip.exists }
        XCTAssertTrue(left, """
            a posted file leaves the strip; busy notice shown: \
            \(app.staticTexts["The gram store is busy."].exists), send enabled: \
            \(send.isEnabled), chips: \(app.descendants(matching: .any).matching(identifier: "gram-attachment").count), \
            probe: \(probe.label)
            """)
    }

    /// A manual Refresh says how it went in the plain status line, not as a failure
    /// (herdrup#1000), and visibly where it was tapped: in the pill sheet on a phone, whose
    /// sheet covers the banner (herdrup#1010). Waits for the result itself, not the
    /// "Refreshing…" that precedes it (herdrup#1030), and keeps a screenshot of it as drawn.
    func testManualRefreshSaysHowItWentAsPlainStatus() {
        let app = launchGram()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let refresh = openRefresh(app)
        refresh.tap()
        let status = refreshStatus(app)
        XCTAssertTrue(waitForRefreshStatus(status, ["Up to date", "Refreshed"], timeout: 15),
                      "a manual refresh should end in its plain result, got \(describe(status))")
        XCTAssertTrue(status.isHittableOnScreen, "the refresh result should be visible where Refresh was tapped")
        attach(app, "gram-refresh-status")
    }

    /// A second Refresh replaces the first one's result with progress at once: an old "Up to
    /// date" must not stand for a request still out. `HERDR_MOCK_GRAM_HOLD_POLL` holds every
    /// head `gram.list` after the page's first for 4 s (nothing here marks a message read), so
    /// the second request is still unanswered while the status is read.
    func testASecondRefreshShowsProgressNotTheLastResult() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_HOLD_POLL": "1"])
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))
        let refresh = openRefresh(app)
        refresh.tap()
        let status = refreshStatus(app)
        // 4 s held, or 8 s when the tap queues behind a held poll.
        XCTAssertTrue(waitForRefreshStatus(status, ["Up to date", "Refreshed"], timeout: 15),
                      "the first refresh should end in its result, got \(describe(status))")
        refresh.tap()
        XCTAssertTrue(waitForRefreshStatus(status, ["Refreshing…"], timeout: 2),
                      "a new refresh should replace the last result with progress, got \(describe(status))")
        XCTAssertTrue(waitForRefreshStatus(status, ["Up to date", "Refreshed"], timeout: 15),
                      "the second refresh should end in its own result, got \(describe(status))")
    }

    /// A Refresh that fails says so where it was tapped, as a failure line (herdrup#1029):
    /// `HERDR_MOCK_GRAM_LIST_FAIL` answers the page's first head `gram.list` and refuses every
    /// later one, so the refresh fails with the first page on screen.
    func testAFailedRefreshSaysSoWhereItWasTapped() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_LIST_FAIL": "1"])
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10), "the first page should load")
        let refresh = openRefresh(app)
        refresh.tap()
        let status = refreshStatus(app)
        XCTAssertTrue(waitForRefreshStatus(status, ["Refresh failed. Showing the last loaded messages."], timeout: 15),
                      "a failed refresh should say so where it was tapped, got \(describe(status))")
        XCTAssertTrue(status.isHittableOnScreen, "the failure should be visible where Refresh was tapped")
        attach(app, "gram-refresh-failed")
    }

    /// Opens where Refresh lives, the "Gram ›" pill's sheet on iPhone or the sidebar on iPad and
    /// Mac, and returns the button.
    private func openRefresh(_ app: XCUIApplication) -> XCUIElement {
        if !hasSidebar {
            let pill = app.buttons["gram-header-pill"]
            XCTAssertTrue(pill.exists(within: 5), "the header should show the Gram pill")
            pill.tap()
        }
        let refresh = app.buttons["Refresh"].firstMatch
        XCTAssertTrue(refresh.exists(within: 5), "Refresh should be offered")
        return refresh
    }

    /// Where a manual refresh's outcome shows: the sheet's row on iPhone (the sheet covers the
    /// banner), the banner beside the sidebar.
    private func refreshStatus(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts[hasSidebar ? "gram-refresh-status" : "gram-sheet-refresh-status"]
    }

    /// Waits until the refresh status is on screen and reads one of `labels`.
    private func waitForRefreshStatus(_ status: XCUIElement, _ labels: [String], timeout: TimeInterval) -> Bool {
        waitForPredicate(NSPredicate(format: "exists == true AND label IN %@", labels), object: status, timeout: timeout)
    }

    private func describe(_ status: XCUIElement) -> String {
        status.exists ? "\"\(status.label)\"" : "no status"
    }

    /// The header floats over the feed with no band, but the feed's top stops below it: scrolled
    /// to the top, the oldest loaded message is clear of the header's controls and hittable.
    func testOldestMessageClearsTheFloatingHeaderAtTheTop() {
        let app = launchGram()
        let feed = app.scrollViews["gram-feed"]
        XCTAssertTrue(feed.exists(within: 10), "the Gram feed should load")
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))

        let oldest = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Picked up the deploy ticket.")).firstMatch
        let oldestBubble = app.descendants(matching: .any)["gram-bubble-g9"]
        for _ in 0..<6 { feed.swipeDown(velocity: .fast) }
        // Let the scroll settle: the oldest bubble stops moving.
        XCTAssertTrue(oldest.exists(within: 3))
        oldestBubble.waitForSettledFrame()
        XCTAssertTrue(oldest.isHittableOnScreen,
                      "at the top, the oldest loaded message is on screen and hittable")

        let pill = app.buttons["gram-header-pill"]
        XCTAssertTrue(pill.exists, "the floating header shows the Gram pill")
        XCTAssertGreaterThanOrEqual(oldestBubble.frame.minY, pill.frame.maxY,
                                    "at the top, the oldest message sits below the floating header")
        if hasSidebar {
            XCTAssertTrue(app.buttons["gram-saved-toggle"].exists,
                          "iPad/Mac float a Saved capsule at the header's right")
        }
    }

    /// The attachment card of message `id`: the whole card is its Open button.
    /// The bubble is a SwiftUI container (`.accessibilityElement(children: .contain)`), so an
    /// `.other`; the typed query resolves without walking every element type.
    private func attachmentCard(_ app: XCUIApplication, message id: String) -> XCUIElement {
        app.otherElements["gram-bubble-\(id)"]
            .descendants(matching: .button)["gram-attachment-open"].firstMatch
    }

    /// #1195: tapping a quote whose original was deleted says so (it did nothing).
    func testTappingAQuoteOfADeletedMessageSaysItIsGone() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_QUOTE": "1"])
        let quote = app.buttons["gram-reply-preview-gone1"]
        XCTAssertTrue(quote.exists(within: 10), "the reply should show what it quotes")
        for _ in 0..<3 where !quote.isHittableOnScreen { app.swipeUp() }
        quote.tap()
        let status = app.staticTexts["gram-jump-status"]
        XCTAssertTrue(status.exists(within: 4))
        XCTAssertEqual(status.label, "Original message is no longer available")
    }

    /// clientloop's zip (g2): tapping anywhere on its card opens it, and the card carries no
    /// Open / Save to Files bar of its own.
    func testTappingAFileCardOpensIt() {
        let app = launchGram()
        let card = attachmentCard(app, message: "g2")
        XCTAssertTrue(card.exists(within: 10), "the zip should draw as a file card")
        for _ in 0..<3 where !card.isHittableOnScreen { app.swipeUp() }
        XCTAssertEqual(card.label, "Open amigo-poc-scaffold.zip", "the card is one button that opens the file")
        let bubble = app.descendants(matching: .any)["gram-bubble-g2"]
        XCTAssertEqual(bubble.descendants(matching: .button).matching(identifier: "gram-attachment-open").count, 1,
                       "one Open target: the card itself")
        XCTAssertFalse(app.descendants(matching: .any)["gram-attachment-save"].exists,
                       "Save to Files is no longer a button on the card")
        XCTAssertFalse(bubble.buttons["Open"].exists, "no separate Open button")

        card.tap()
        let probe = app.descendants(matching: .any)["gram-opened-file"].firstMatch
        XCTAssertTrue(probe.exists(within: 5), "the DEBUG opened-file probe should be present")
        let opened = NSPredicate(format: "label BEGINSWITH %@", "opened:")
        XCTAssertTrue(waitForPredicate(opened, object: probe, timeout: 10),
                       "tapping the card should download the file and hand it to a viewer; probe says \(probe.label)")
    }

    /// Long-pressing the file card offers Save to Files in the message's menu, beside the
    /// message's own actions (one menu, not two).
    func testLongPressingAFileCardOffersSaveToFiles() {
        let app = launchGram()
        let card = attachmentCard(app, message: "g2")
        XCTAssertTrue(card.exists(within: 10), "the zip should draw as a file card")
        for _ in 0..<3 where !card.isHittableOnScreen { app.swipeUp() }

        card.press(forDuration: 1.2)
        let save = app.buttons["Save to Files"].firstMatch
        XCTAssertTrue(save.exists(within: 5), "the card's menu should offer Save to Files")
        XCTAssertTrue(app.buttons["Delete"].firstMatch.exists, "the same menu keeps the message's actions")
    }

    /// herdr#298: a file the store expired keeps its message. trend-scout's caption-less
    /// chart (g12) draws as just the expired card, never an empty bubble; its export (g11)
    /// draws the card under its text. The card names the file and says it is no longer
    /// available; it is not a button, has no Open or Save to Files, and tapping it fetches
    /// nothing.
    func testAnExpiredAttachmentDrawsAsAnInertCard() {
        let app = launchGram()
        let bubble = app.descendants(matching: .any)["gram-bubble-g12"]
        XCTAssertTrue(bubble.exists(within: 10), "the file-only expired message should draw")
        let card = bubble.descendants(matching: .any)["gram-attachment-expired"].firstMatch
        reveal(card, in: app, older: true)
        XCTAssertTrue(card.isHittableOnScreen, "the expired file should draw as a card on screen")
        XCTAssertEqual(card.label, "trend-chart.png, no longer available")
        XCTAssertNotEqual(card.elementType, .button, "an expired file is not a button")
        XCTAssertEqual(bubble.descendants(matching: .button).count, 0, "nothing in the expired card opens")
        XCTAssertFalse(bubble.descendants(matching: .any)["gram-image-preview-g12"].exists,
                       "an expired image draws no picture card")
        // Not an empty bubble: the message is the card alone (its padded box holds the name
        // and status lines, the element's frame), with no second, empty bubble beside it.
        XCTAssertGreaterThan(card.frame.height, 30, "the card draws its name and status")
        XCTAssertTrue(bubble.frame.insetBy(dx: -1, dy: -1).contains(card.frame), "the card is the message's bubble")
        XCTAssertLessThan(bubble.frame.height, card.frame.height + 30,
                          "the file-only message is the card alone, with no empty bubble beside it")

        let withText = app.descendants(matching: .any)["gram-bubble-g11"]
        XCTAssertTrue(withText.exists(within: 5))
        let textCard = withText.descendants(matching: .any)["gram-attachment-expired"].firstMatch
        XCTAssertTrue(textCard.exists, "the expired file draws under its message's text")
        XCTAssertEqual(textCard.label, "trend-export.csv, no longer available")
        XCTAssertTrue(withText.staticTexts["Raw export of the run, for the record."].exists,
                      "the message's own text stays")
        XCTAssertEqual(withText.descendants(matching: .button).matching(identifier: "gram-attachment-open").count, 0)

        let calls = probe(app, "gram-get-file-calls")
        card.tap()
        // Kept: an inert tap must have had time to act before "nothing was fetched" means anything.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(waitForGetFileCalls(calls, "g12", 0, timeout: 0.5),
                      "tapping the expired card fetches nothing; probe says \(calls.label)")
        XCTAssertTrue(waitForGetFileCalls(calls, "g11", 0, timeout: 0.5),
                      "the expired export is never fetched; probe says \(calls.label)")
        XCTAssertFalse(probe(app, "gram-opened-file").label.hasPrefix("opened:"), "tapping it opens nothing")

        card.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Delete"].firstMatch.exists(within: 5),
                      "the message's own menu stays")
        XCTAssertFalse(app.buttons["Save to Files"].exists, "an expired file has nothing to save")
        XCTAssertFalse(app.buttons["Open"].exists, "an expired file has nothing to open")
    }

    /// A message saved while its file was live, whose file the store expires afterwards
    /// (`HERDR_MOCK_GRAM_EXPIRE_SAVED`: the next `gram.list` answers a saved g2 with its zip as
    /// `expired_file`): once the inbox load brings the expiry, the Saved copy shows the
    /// non-interactive expired chip, not the old Open chip, and tapping it fetches nothing.
    func testASavedCopyStopsOfferingAFileTheStoreExpired() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_EXPIRE_SAVED": "1"])
        let card = attachmentCard(app, message: "g2")
        XCTAssertTrue(card.exists(within: 10), "precondition: the zip is a live file card")
        for _ in 0..<3 where !card.isHittableOnScreen { app.swipeUp() }
        card.press(forDuration: 1.2)
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.exists(within: 5), "the message menu offers Save")
        save.tap()

        // The next poll answers g2 with its file expired; the inbox redraws it as such.
        let bubble = app.descendants(matching: .any)["gram-bubble-g2"]
        let inboxExpired = bubble.descendants(matching: .any)["gram-attachment-expired"].firstMatch
        XCTAssertTrue(inboxExpired.exists(within: 15), "the mock should expire the saved message's file")

        let toggle = app.buttons["gram-saved-toggle"]
        XCTAssertTrue(toggle.exists(within: 5))
        toggle.tap()
        // The one saved message: its row folds into the feed's element, so look in the feed.
        let saved = app.scrollViews["gram-saved-feed"]
        XCTAssertTrue(saved.exists(within: 5), "the Saved feed should show")
        XCTAssertTrue(saved.staticTexts["hetzner-1/clientloop"].exists(within: 5),
                      "Saved should hold the copy of g2")
        let chip = saved.descendants(matching: .any)["gram-attachment-expired"].firstMatch
        XCTAssertTrue(chip.exists(within: 3), "the saved copy should show the file as expired")
        XCTAssertEqual(chip.label, "amigo-poc-scaffold.zip, no longer available")
        XCTAssertNotEqual(chip.elementType, .button, "an expired file is not a button")
        XCTAssertEqual(saved.buttons.matching(NSPredicate(format: "label CONTAINS %@", "amigo-poc-scaffold.zip")).count, 0,
                       "the saved copy no longer offers the file to open")

        let calls = probe(app, "gram-get-file-calls")
        chip.tap()
        // Kept: an inert tap must have had time to act before "nothing was fetched" means anything.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(waitForGetFileCalls(calls, "g2", 0, timeout: 0.5),
                      "tapping the expired chip fetches nothing; probe says \(calls.label)")
        chip.press(forDuration: 1.2)
        XCTAssertFalse(app.buttons["Open"].exists(within: 2), "an expired file has nothing to open")
        XCTAssertFalse(app.buttons["Save to Files…"].exists, "an expired file has nothing to save")
    }

    /// Saving a message from its menu redraws that row with the saved badge, and unsaving
    /// removes it. Guards GramRow's `==`: a row that skipped `isSaved` would stay stale.
    func testSavingAMessageRedrawsItsBadge() {
        // A Gram pass at every touch-down (as a poll landing mid-tap): the open menu must
        // still take the tap (#437).
        // Nothing unread (`HERDR_MOCK_GRAM_READ`), so the feed opens at g1, the newest.
        let app = launchGram(environment: ["HERDR_REDRAW_ON_TOUCH": "1", "HERDR_MOCK_GRAM_READ": "1"])
        let bubble = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(bubble.exists(within: 10), "the newest message should draw")
        let badge = bubble.descendants(matching: .any)["gram-saved-badge"]
        XCTAssertFalse(badge.exists, "precondition: not saved")

        bubble.press(forDuration: 1.2)
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.exists(within: 5), "the message menu offers Save")
        save.tap()
        XCTAssertTrue(badge.exists(within: 3), "a saved message shows its badge")

        bubble.press(forDuration: 1.2)
        let unsave = app.buttons["Unsave"].firstMatch
        XCTAssertTrue(unsave.exists(within: 5), "a saved message's menu offers Unsave")
        unsave.tap()
        XCTAssertTrue(badge.gone(within: 3), "unsaving removes the badge")
    }

    /// A DEBUG probe element by identifier (its state is in its label).
    private func probe(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// Waits until `element`'s label matches the regular expression `pattern`.
    private func waitForLabel(_ element: XCUIElement, matching pattern: String, timeout: TimeInterval) -> Bool {
        waitForPredicate(NSPredicate(format: "label MATCHES %@", pattern), object: element, timeout: timeout)
    }

    /// Waits until the feed's message stack (`gram-feed-messages`) reports `count` loaded messages.
    private func waitForCount(_ messages: XCUIElement, _ count: Int, timeout: TimeInterval) -> Bool {
        let loaded = NSPredicate(format: "value == %@", "\(count) messages")
        return waitForPredicate(loaded, object: messages, timeout: timeout)
    }

    /// Waits until the feed has finished putting the reader's place back after an older page
    /// landed above it, and FAILS unless that restore landed on `messageID` (#705).
    ///
    /// The loaded count (`waitForCount`) changes in the same update that draws the new rows,
    /// at the old scroll offset, so for that moment the previously-top message sits a page
    /// lower, off screen. The feed then scrolls it back over several layout passes (up to ten
    /// 60 ms tries, then 100 ms, longer on a loaded runner). A test that read the row the
    /// moment the count changed raced that restore. The feed's own receipt
    /// (`gram-feed-anchor`: "restoring <id>", then "settled <id>" or "unsettled <id>") says
    /// when it is over, and whether the restore itself missed.
    private func waitForPlaceRestored(_ app: XCUIApplication, at messageID: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let receipt = pollLabel(app, "gram-feed-anchor", "the feed should finish restoring the reader's place",
                                timeout: 15, file: file, line: line) {
            $0.hasSuffix(" \(messageID)") && !$0.hasPrefix("restoring")
        }
        XCTAssertEqual(receipt, "settled \(messageID)",
                       "the feed's place restore should land on the previously-top message", file: file, line: line)
    }

    /// Polls rather than using XCTest's asynchronous waiter, which can time out during a slow
    /// accessibility query even when the observed state already matches.
    private func waitForPredicate(_ matches: NSPredicate, object: Any?, timeout: TimeInterval) -> Bool {
        poll(timeout, every: 0.2) { matches.evaluate(with: object) }
    }

    /// Waits until `gram-get-file-calls` reports `count` `gram.get_file` calls for `id` (the
    /// label reads e.g. "g2=0 g3=1"). Polls the label directly: a predicate waiter with a
    /// regex re-checked too rarely for these short windows and failed on a matching label.
    private func waitForGetFileCalls(_ probe: XCUIElement, _ id: String, _ count: Int,
                                     timeout: TimeInterval) -> Bool {
        let wanted = "\(id)=\(count)"
        return poll(timeout, every: 0.2) { probe.label.split(separator: " ").contains(Substring(wanted)) }
    }

    /// Scrolls the feed until `element` is on screen below the floating header (the header is
    /// see-through: a row behind it is "hittable" for XCUITest but not visible, and the app
    /// rightly does not count it as seen). Down for older rows, up for newer.
    private func reveal(_ element: XCUIElement, in app: XCUIApplication, older: Bool) {
        let feed = app.scrollViews["gram-feed"]
        let header = app.buttons["gram-header-pill"]
        // The header floats over the feed and neither moves with a scroll: read them once.
        let feedFrame = feed.frame
        let headerBottom = header.exists ? header.frame.maxY : feedFrame.minY
        // `element` is a nested query (seconds per resolve on CI), so each look resolves it as
        // few times as it can: two frame reads 0.25 s apart that agree prove the scroll came
        // to rest (`waitForStable`), and hittability is asked only once that frame is in the band.
        for swipe in 0...12 {
            if element.exists {
                let frame = waitForStable(timeout: 3, interval: 0.25) { element.frame }.value
                if frame.minY >= headerBottom, frame.maxY <= feedFrame.maxY, element.isHittableOnScreen { return }
            }
            guard swipe < 12 else { return }
            if older { feed.swipeDown(velocity: .slow) } else { feed.swipeUp(velocity: .slow) }
        }
    }

    /// vetrina's image (g3) shows its picture without a tap: the card fetches it through the
    /// download cache while on screen and decodes a preview (the DEBUG
    /// `gram-image-preview-g3` probe says "placeholder" / "preview").
    func testImageCardShowsAPreviewWithoutOpening() {
        let app = launchGram()
        let card = attachmentCard(app, message: "g3")
        XCTAssertTrue(card.exists(within: 10), "the image should draw as an image card")
        XCTAssertEqual(card.label, "Open vetrina-live.png, 412 KB")
        reveal(card, in: app, older: true)
        let preview = probe(app, "gram-image-preview-g3")
        XCTAssertTrue(waitForLabel(preview, matching: "preview", timeout: 8),
                      "the image card should decode its preview on its own; probe says \(preview.label)")
        attach(app, "gram-image-preview")
    }

    /// Opening an image whose preview already landed opens the cached file: the daemon is
    /// asked for g3 once, by the prefetch, never again by the open.
    func testOpeningAPreviewedImageDoesNotFetchItAgain() {
        let app = launchGram()
        let card = attachmentCard(app, message: "g3")
        XCTAssertTrue(card.exists(within: 10), "the image should draw as an image card")
        reveal(card, in: app, older: true)
        XCTAssertTrue(waitForLabel(probe(app, "gram-image-preview-g3"), matching: "preview", timeout: 8),
                      "the preview should land first")
        let calls = probe(app, "gram-get-file-calls")
        XCTAssertTrue(waitForGetFileCalls(calls, "g3", 1, timeout: 3),
                      "the prefetch fetched g3 once; probe says \(calls.label)")

        card.tap()
        let opened = probe(app, "gram-opened-file")
        XCTAssertTrue(waitForLabel(opened, matching: "opened:vetrina-live\\.png", timeout: 5),
                      "tapping the card should open the image; probe says \(opened.label)")
        // Kept: past the probe's poll, so a second fetch would show (it must NOT).
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(waitForGetFileCalls(calls, "g3", 1, timeout: 1),
                      "the open must reuse the cached file, not fetch it again; probe says \(calls.label)")
    }

    /// #451: closing the HTML/SVG viewer must leave the download cache alone. A cached open
    /// hands the viewer the cache entry itself, and the viewer used to delete its file on
    /// close, so every reopen fetched the report again (`HERDR_MOCK_GRAM_HTML`: gh1 is an
    /// HTML file). Opened, closed, opened again: the daemon is asked for gh1 once.
    func testClosingTheHtmlViewerKeepsTheCachedFile() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_HTML": "1"])
        let card = attachmentCard(app, message: "gh1")
        XCTAssertTrue(card.exists(within: 10), "the HTML file should draw as a file card")
        for _ in 0..<3 where !card.isHittableOnScreen { app.swipeUp() }
        let done = app.buttons["Done"].firstMatch
        let gone = NSPredicate(format: "exists == false")
        for open in 1...2 {
            card.tap()
            XCTAssertTrue(done.exists(within: 10),
                          "open \(open): the report should show in the web viewer")
            done.tap()
            XCTAssertTrue(waitForPredicate(gone, object: done, timeout: 5),
                          "open \(open): Done should close the viewer")
        }
        let opened = probe(app, "gram-opened-file")
        XCTAssertEqual(opened.label, "opened:run-report.html")
        // Kept: past the probe's poll, so a second fetch would show (it must NOT).
        Thread.sleep(forTimeInterval: 1)
        let calls = probe(app, "gram-get-file-calls")
        XCTAssertTrue(waitForGetFileCalls(calls, "gh1", 1, timeout: 1),
                      "the reopen must use the cached file, not fetch it again; probe says \(calls.label)")
    }

    /// The feed is an eager stack, so a drawn row exists whether it is seen or not: the
    /// image card must fetch only once it is really on screen. Fourteen newer messages
    /// (`HERDR_MOCK_GRAM_NEWER`) put g3 above the fold, inside a window that draws it, with
    /// nothing unread (`HERDR_MOCK_GRAM_READ`) so the feed opens at the newest, not at g4.
    func testAnImageCardAboveTheFoldFetchesOnlyOnceScrolledIntoView() {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_NEWER": "1", "HERDR_MOCK_GRAM_READ": "1",
                                           "HERDR_GRAM_RENDER_WINDOW": "200"])
        let newest = app.descendants(matching: .any)["gram-bubble-gn14"]
        XCTAssertTrue(newest.exists(within: 10), "the newer messages should load")
        XCTAssertTrue(newest.waitForHittable(timeout: 5), "the feed opens at the newest message")
        let card = attachmentCard(app, message: "g3")
        XCTAssertTrue(card.exists, "the image row is drawn")
        XCTAssertFalse(card.isHittableOnScreen, "precondition: the image sits above the fold")

        // Kept: past the landing, the prefetch delay and the probe's poll; an off-screen
        // fetch must NOT have happened in that window.
        Thread.sleep(forTimeInterval: 2)
        let calls = probe(app, "gram-get-file-calls")
        XCTAssertTrue(waitForGetFileCalls(calls, "g3", 0, timeout: 1),
                      "an image card off screen must not fetch; probe says \(calls.label)")

        reveal(card, in: app, older: true)
        XCTAssertTrue(card.isHittableOnScreen, "scrolling up should bring the image on screen")
        XCTAssertTrue(waitForGetFileCalls(calls, "g3", 1, timeout: 5),
                      "on screen, the card fetches its preview once; probe says \(calls.label)")
        XCTAssertTrue(waitForLabel(probe(app, "gram-image-preview-g3"), matching: "preview", timeout: 8),
                      "and draws it")
    }

    /// A prefetch never holds up an open: with g3's download held in flight for 10 s
    /// (`HERDR_MOCK_GRAM_FILE_DELAY`), opening the zip (g2) still opens it at once.
    func testAPrefetchDoesNotBlockOpeningAnotherFile() {
        // Held for 10 minutes, i.e. for the whole test: a slow CI runner took ~90 s to scroll
        // the image into view (run 38629962966), longer than the earlier 60 s hold, and the
        // preview landed before the precondition check. The test ends when the zip opens.
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_FILE_DELAY": "g3=600"])
        let image = attachmentCard(app, message: "g3")
        XCTAssertTrue(image.exists(within: 10), "the image should draw as an image card")
        reveal(image, in: app, older: true)
        let calls = probe(app, "gram-get-file-calls")
        XCTAssertTrue(waitForGetFileCalls(calls, "g3", 1, timeout: 5),
                      "the image's prefetch should be in flight; probe says \(calls.label)")
        XCTAssertEqual(probe(app, "gram-image-preview-g3").label, "placeholder",
                       "precondition: the held download has not landed")

        let file = attachmentCard(app, message: "g2")
        reveal(file, in: app, older: false)
        file.tap()
        let opened = probe(app, "gram-opened-file")
        XCTAssertTrue(waitForLabel(opened, matching: "opened:.+", timeout: 4),
                      "the zip should open while the image is still downloading; probe says \(opened.label)")
        XCTAssertTrue(waitForGetFileCalls(calls, "g2", 1, timeout: 2),
                      "the open fetched the zip itself; probe says \(calls.label)")
    }

    /// #574: a download started in Gram keeps going while the reader is on Agents. The zip
    /// (g2) is held in flight for 20 s (`HERDR_MOCK_GRAM_FILE_DELAY`); the reader opens it,
    /// goes to Agents (the phone's tab bar, the iPad's sidebar) and comes back. The card's
    /// ring is still there, the file opens when its bytes land, and the daemon was asked for
    /// it ONCE: the page going off screen used to cancel the download, so it never landed and
    /// the reader had to tap again, which asked again.
    func testADownloadKeepsGoingWhileTheReaderIsOnAgents() {
        // The hold must outlast every step before the return to Gram below (up to ~32 s of
        // waits on a slow runner), or the download finishes first and the card rightly shows
        // the file, not the ring (failed that way on two CI runs at 20 s).
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_FILE_DELAY": "g2=60"])
        let file = attachmentCard(app, message: "g2")
        XCTAssertTrue(file.exists(within: 10), "the zip should draw as a file card")
        reveal(file, in: app, older: false)
        file.tap()
        let downloading = NSPredicate(format: "value BEGINSWITH %@", "Downloading")
        XCTAssertTrue(waitForPredicate(downloading, object: file, timeout: 5),
                      "the card should show its download; value \(file.value ?? "nil")")
        let calls = probe(app, "gram-get-file-calls")
        XCTAssertTrue(waitForGetFileCalls(calls, "g2", 1, timeout: 5),
                      "the open asked the daemon for the zip; probe says \(calls.label)")

        // The phone's tab bar, or the iPad's sidebar (where the page is rebuilt per section).
        let sections: XCUIElement = hasSidebar ? app : app.tabBars.firstMatch
        let agents = sections.buttons["Agents"].firstMatch
        XCTAssertTrue(agents.exists(within: 5))
        agents.tap()
        XCTAssertTrue(file.waitForNotHittable(timeout: 5), "Agents should cover Gram")
        // Kept: long enough for the page's teardown to have run, well inside the 60 s hold;
        // the teardown has no UI to wait on, and time away is what the test is about.
        Thread.sleep(forTimeInterval: 2)
        sections.buttons["Gram"].firstMatch.tap()

        XCTAssertTrue(file.exists(within: 10), "back on Gram, the zip's card is drawn")
        XCTAssertTrue(waitForPredicate(downloading, object: file, timeout: 5),
                      "back on Gram, the download's ring is on the card again; value \(file.value ?? "nil")")
        let opened = probe(app, "gram-opened-file")
        // Any name: the mock answers every non-image file with the same fixture.
        XCTAssertTrue(waitForLabel(opened, matching: "opened:.+", timeout: 80),
                      "the download should finish and open the zip; probe says \(opened.label)")
        // Kept: past the probe's poll, so a second request would show (it must NOT).
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(waitForGetFileCalls(calls, "g2", 1, timeout: 1),
                      "the download must not have started again; probe says \(calls.label)")
        attach(app, "gram-download-after-agents")
    }

    /// iPad/Mac: the sidebar lists Gram's two conversations, Gram selected, and selecting Saved
    /// swaps the feed in place (the mock inbox's senders leave; Saved holds only local copies,
    /// and no test saves one). Selecting Gram brings them back.
    func testSidebarConversationsSwitchTheFeed() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .phone,
                      "the conversation rows are the iPad/Mac sidebar's; iPhone has no sidebar")
        let app = launchGram()

        let gram = app.buttons["gram-conversation-gram"]
        let saved = app.buttons["gram-conversation-saved"]
        XCTAssertTrue(gram.exists(within: 10), "the sidebar should list the Gram conversation")
        XCTAssertTrue(saved.exists, "the sidebar should list the Saved conversation")
        XCTAssertTrue(gram.isSelected, "Gram is the conversation shown at first")
        XCTAssertFalse(saved.isSelected)
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10),
                      "the Gram feed shows the mock inbox")

        saved.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].gone(within: 5),
                      "selecting Saved should replace the Gram feed")
        // A floating sidebar (portrait iPad) goes away on the choice, as Messages' does:
        // bring it back to read the selection.
        if app.showSidebarIfHidden() {
            XCTAssertTrue(saved.waitForHittable(timeout: 5), "the floating sidebar comes back with its rows")
        }
        XCTAssertTrue(saved.isSelected, "Saved should read as selected")
        XCTAssertFalse(gram.isSelected)

        gram.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5),
                      "selecting Gram should bring the feed back")
        app.showSidebarIfHidden()
        XCTAssertTrue(gram.exists(within: 5))
        XCTAssertTrue(gram.isSelected)
    }

    /// Reported on TestFlight 170: the keyboard could not be dismissed from the composer.
    /// Whenever a full software keyboard is on screen the composer must offer the button,
    /// and tapping it must put the keyboard away.
    func testFullSoftwareKeyboardCanBeDismissedFromComposer() throws {
        let app = launchGram()
        let field = app.textViews["gram-composer-input"]
        XCTAssertTrue(field.exists(within: 10))
        field.tap()
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists(within: 5), keyboard.frame.height >= 150 else {
            throw XCTSkip("no full software keyboard on this destination; nothing to dismiss")
        }
        let collapse = app.buttons["Collapse keyboard"].firstMatch
        XCTAssertTrue(collapse.exists(within: 5), "a visible software keyboard must be dismissible")
        collapse.tap()
        XCTAssertTrue(keyboard.gone(within: 5), "the collapse button puts the keyboard away")
    }

    /// A reader at the newest message who starts typing stays there, as in Messages: the
    /// keyboard shrinks the feed, and the newest message must stay visible above the composer
    /// (not slide under it, and no "New messages" pill when nothing arrived). Nothing unread
    /// (`HERDR_MOCK_GRAM_READ`), so the feed opens at the newest.
    func testReaderAtTheBottomStaysThereWhenTheKeyboardComesUp() throws {
        let app = launchGram(environment: ["HERDR_MOCK_GRAM_READ": "1"])
        let newest = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(newest.exists(within: 10))
        XCTAssertTrue(newest.isHittableOnScreen, "the feed opens at the newest message")
        let field = app.textViews["gram-composer-input"]
        field.tap()
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists(within: 5), keyboard.frame.height >= 150 else {
            throw XCTSkip("no software keyboard on this destination: the feed does not shrink")
        }
        field.typeText("ok")
        let card = app.descendants(matching: .any)["composer-card"].firstMatch
        let settled = NSPredicate { _, _ in newest.exists && newest.frame.maxY <= card.frame.minY + 1 && newest.isHittableOnScreen }
        XCTAssertTrue(waitForPredicate(settled, object: nil, timeout: 3),
                       "the newest message should stay visible above the composer")
        XCTAssertFalse(app.buttons["gram-new-messages"].exists, "nothing new arrived: no pill")
    }

    func testComposerStartsAsOneRowThenDropsToToolbarAndScrolls() {
        let app = launchGram()

        let field = app.textViews["gram-composer-input"]
        let send = app.buttons["gram-send-button"]
        XCTAssertTrue(field.exists(within: 10))

        field.tap()
        field.typeText("one")
        XCTAssertTrue(send.exists(within: 5))
        field.waitForSettledFrame()
        let oneLine = field.frame
        let sendBottom = send.frame.maxY
        XCTAssertEqual(oneLine.midY, send.frame.midY, accuracy: 4,
                       "a one-line message shares a single row with the send button")
        // No dead strip above a one-row composer (review f1 on #297 suspected an empty
        // attachment slot added 8 points; it does not, and this keeps it that way).
        let card = app.descendants(matching: .any)["composer-card"].firstMatch
        XCTAssertTrue(card.exists)
        XCTAssertLessThanOrEqual(card.frame.height - send.frame.height, 13,
                                 "a one-row composer is the button row plus its padding, with no dead space")

        field.typeText("\ntwo\nthree")
        _ = poll(5, every: 0.1) { field.frame.height > oneLine.height }
        field.waitForSettledFrame()
        let threeLines = field.frame
        XCTAssertGreaterThan(threeLines.height, oneLine.height)
        XCTAssertEqual(send.frame.maxY, sendBottom, accuracy: 2)
        XCTAssertLessThanOrEqual(threeLines.maxY, send.frame.minY + 1,
                                 "wrapped text moves above a toolbar holding the buttons")
        XCTAssertTrue(send.isHittableOnScreen)
        attach(app, "gram-composer-three-lines")

        // The pull-to-expand editor: the handle appears at three lines, a tap opens a
        // taller editor above a fixed send button, and a second tap closes it.
        let handle = app.descendants(matching: .any)["composer-expand-handle"].firstMatch
        XCTAssertTrue(handle.exists(within: 3), "three lines offer the expand handle")
        handle.tap()
        _ = poll(5, every: 0.1) { field.frame.height > threeLines.height + 20 }
        XCTAssertGreaterThan(field.frame.height, threeLines.height + 20, "tapping the handle opens the editor")
        XCTAssertEqual(send.frame.maxY, sendBottom, accuracy: 2, "opening the editor does not move send")
        attach(app, "gram-composer-editor")
        handle.tap()
        _ = poll(5, every: 0.1) { abs(field.frame.height - threeLines.height) <= 2 }
        XCTAssertEqual(field.frame.height, threeLines.height, accuracy: 2, "a second tap closes it")

        field.typeText("\nfour\nfive")
        _ = poll(5, every: 0.1) { field.frame.height > threeLines.height }
        field.waitForSettledFrame()
        let fiveLines = field.frame
        XCTAssertGreaterThan(fiveLines.height, threeLines.height)
        field.typeText("\nsix\nseven")
        // Kept: a negative check; the field must have had time to grow, and must NOT.
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(field.frame.height, fiveLines.height, accuracy: 2,
                       "past five lines the text scrolls instead of growing")
        XCTAssertEqual(send.frame.maxY, sendBottom, accuracy: 2)
        XCTAssertTrue((field.value as? String)?.contains("seven") == true)
        XCTAssertTrue(send.isHittableOnScreen)
    }
}
