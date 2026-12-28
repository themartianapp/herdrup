import XCTest
import UIKit

/// One running home tree crosses the cover/inner layout boundary; no app relaunch.
final class DuoTransitionTests: TerminalInteractionTestCase {
    private func start(environment: [String: String] = [:]) throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Needs room for the regular layout and a 390-point compact viewport")
        }
        var env = environment
        env["HERDR_LAYOUT_TRANSITIONS"] = "1"
        launch("resize", environment: env, fresh: !environment.isEmpty)
    }

    private func transition(_ layout: String) {
        app.buttons["fixture-layout-\(layout)"].tap()
        XCTAssertTrue(poll(5, every: 0.1) {
            self.app.staticTexts["fixture-layout-state"].label == layout
        })
    }

    private func editor(_ identifier: String) throws -> XCUIElement {
        let candidates = app.textViews.matching(identifier: identifier)
        XCTAssertTrue(poll(10, every: 0.1) {
            candidates.allElementsBoundByIndex.contains { $0.isHittableOnScreen }
        })
        return try XCTUnwrap(candidates.allElementsBoundByIndex.first { $0.isHittableOnScreen })
    }

    /// The fixture keeps RESIZE-BRAVO's pane warm behind RESIZE-ALFA's, with its own reply
    /// editor. Only the front editor may answer to the identifier. When both did, `editor`
    /// returned an element bound by INDEX, the order followed the two editors' frames, and
    /// the composer's spring into the one-row regular layout re-ordered them between the hit
    /// test and the value read: the read landed on BRAVO's empty editor (#677).
    private func assertOneReplyInput(_ when: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(app.textViews.matching(identifier: "terminal-reply-input").count, 1,
                       "Only the front pane's editor may be the reply input \(when)", file: file, line: line)
    }

    /// Where the front pane is drawn: its terminal surfaces and its reply editor.
    private func paneFrames() -> [CGRect] {
        var frames = app.descendants(matching: .any).matching(identifier: "terminal-surface")
            .allElementsBoundByIndex.map(\.frame)
        frames.append(app.textViews["terminal-reply-input"].frame)
        return frames
    }

    /// The sidebar floats over the pane, as Messages' does, instead of narrowing it, in a
    /// portrait iPad window (the fixture's `regular`: this shard's 13-inch iPad, 1032 pt wide,
    /// still overlays, as iPadOS does in portrait) and on the unfolded phone (`duo`, regular
    /// width in 669 pt). Opening it leaves the pane exactly where it was and dims it; a tap on
    /// the dimmed pane puts the sidebar away, so does a leftward drag on the panel off its
    /// rows, and so does choosing an agent in it.
    func testSidebarFloatsOverThePaneInPortraitAndOnTheDuo() throws {
        try start()
        let scrim = app.sidebarScrim
        let bravo = app.descendants(matching: .any)["agent-row-ix:b"]
        for layout in ["regular", "duo"] {
            transition(layout)
            _ = try editor("terminal-reply-input")
            XCTAssertFalse(scrim.exists, "\(layout): with an agent open the sidebar starts away")
            let show = try XCTUnwrap(onscreen("Show sidebar", requiringHittable: true),
                                     "\(layout): the pane header offers the sidebar")
            let before = paneFrames()
            attach("\(layout)-sidebar-closed")

            show.tap()
            XCTAssertTrue(scrim.exists(within: 5), "\(layout): the pane dims under the sidebar")
            // Both fixture agents are idle, and the Idle group starts collapsed.
            if !bravo.exists {
                let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
                XCTAssertTrue(idle.waitForHittable(timeout: 5), "\(layout): the panel's own rows take taps")
                idle.tapToExpand()
            }
            XCTAssertTrue(bravo.waitForHittable(timeout: 5), "\(layout): the roster comes out over the pane")
            bravo.waitForSettledFrame()
            XCTAssertNotNil(onscreen("Hide sidebar", requiringHittable: true),
                            "\(layout): the sidebar offers to go away")
            XCTAssertEqual(paneFrames(), before, "\(layout): opening the sidebar must not move or narrow the pane")
            attach("\(layout)-sidebar-open")

            // A tap on the dimmed pane, past the panel, puts it away.
            scrim.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists }, "\(layout): a tap outside closes the sidebar")
            XCTAssertNotNil(onscreen("Show sidebar", requiringHittable: true),
                            "\(layout): the pane's own toggle is back")
            XCTAssertTrue(bravo.waitForNotHittable(timeout: 5), "\(layout): the roster has left the screen")
            XCTAssertEqual(paneFrames(), before, "\(layout): closing the sidebar must not move the pane")
            attach("\(layout)-sidebar-tapped-away")
        }

        // A leftward drag on the panel's empty space, below the two rows, takes it away. (A
        // drag that starts on a row with swipe actions is the row's: AgentFoldersTests.)
        try XCTUnwrap(onscreen("Show sidebar", requiringHittable: true)).tap()
        XCTAssertTrue(bravo.waitForHittable(timeout: 5))
        bravo.waitForSettledFrame()
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let empty = origin.withOffset(CGVector(dx: bravo.frame.midX, dy: app.frame.minY + app.frame.height * 0.7))
        empty.press(forDuration: 0.05, thenDragTo: empty.withOffset(CGVector(dx: -bravo.frame.width, dy: 0)))
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists }, "A leftward drag on the panel closes it")
        XCTAssertTrue(bravo.waitForNotHittable(timeout: 5), "The dragged-away roster has left the screen")
        attach("duo-sidebar-dragged-away")

        // Choosing an agent fronts it and puts the sidebar away.
        try XCTUnwrap(onscreen("Show sidebar", requiringHittable: true)).tap()
        XCTAssertTrue(bravo.waitForHittable(timeout: 5))
        bravo.tap()
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists }, "Choosing an agent closes the sidebar")
        XCTAssertTrue(poll(5, every: 0.1) { (self.probe()["pane"] as? String) == "ix:b" },
                      "The chosen agent is in the pane: \(probe())")
        attach("duo-sidebar-picked-agent")
    }

    /// Pinned, the sidebar stands beside the pane where it would float: nothing is dimmed, the
    /// pane makes room, and choosing an agent leaves it there. Unpinned, it floats again.
    func testPinnedSidebarStaysBesideThePane() throws {
        try start()
        let scrim = app.sidebarScrim
        let input = app.textViews["terminal-reply-input"]
        for layout in ["regular", "duo"] {
            transition(layout)
            _ = try editor("terminal-reply-input")
            let wide = input.frame
            app.showSidebarIfHidden()
            XCTAssertTrue(scrim.exists(within: 5), "\(layout): unpinned, the sidebar floats")
            try XCTUnwrap(onscreen("Pin sidebar", requiringHittable: true), "\(layout): the sidebar offers the pin").tap()
            XCTAssertTrue(scrim.gone(within: 5), "\(layout): a pinned sidebar dims nothing")
            XCTAssertTrue(input.waitForHittable(timeout: 5), "\(layout): the pane is usable beside it")
            input.waitForSettledFrame()
            XCTAssertLessThan(input.frame.width, wide.width, "\(layout): the pane makes room")
            attach("\(layout)-sidebar-pinned")

            let bravo = app.descendants(matching: .any)["agent-row-ix:b"]
            if !bravo.exists {
                app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch.tapToExpand()
            }
            XCTAssertTrue(bravo.waitForHittable(timeout: 5))
            bravo.tap()
            XCTAssertNotNil(onscreen("Hide sidebar", requiringHittable: true),
                            "\(layout): choosing an agent leaves a pinned sidebar out")
            XCTAssertTrue(bravo.isHittableOnScreen, "\(layout): the roster is still there")

            try XCTUnwrap(onscreen("Unpin sidebar", requiringHittable: true)).tap()
            XCTAssertTrue(scrim.exists(within: 5), "\(layout): unpinned, it floats over the pane again")
            app.dismissOverlaySidebar()
        }
    }

    func testTerminalDraftAndStreamSurviveCompactRegularTransitions() throws {
        try start()
        let draft = "Keep this unsent terminal reply"
        let input = try editor("terminal-reply-input")
        assertOneReplyInput("with another pane warm behind it")
        input.tap()
        input.typeText(draft)
        XCTAssertEqual(input.value as? String, draft)
        let originalOpens = try XCTUnwrap(probe()["opens"] as? Int)
        XCTAssertEqual(originalOpens, 1)
        attach("terminal-before-layout-transition")

        for layout in ["compact", "regular", "compact", "regular"] {
            transition(layout)
            assertOneReplyInput("entering \(layout)")
            let retained = try editor("terminal-reply-input")
            XCTAssertEqual(retained.value as? String, draft, "Draft lost entering \(layout)")
            wait { ($0["covered"] as? Bool) == false && ($0["top"] as? String) != nil }
            XCTAssertEqual(probe()["opens"] as? Int, originalOpens,
                           "The selected pane must not remount or reopen its stream")
            attach("terminal-\(layout)")
        }

        for section in ["Gram", "Settings"] {
            // Portrait: the sidebar floats over the pane and is away while an agent is open.
            app.showSidebarIfHidden()
            try XCTUnwrap(onscreen(section, requiringHittable: true)).tap()
            XCTAssertFalse(app.buttons["terminal-find"].exists,
                           "The covered terminal must not expose controls over \(section)")
            try XCTUnwrap(onscreen("Agents", requiringHittable: true)).tap()
            app.dismissOverlaySidebar()
            let returned = try editor("terminal-reply-input")
            assertOneReplyInput("returning from \(section)")
            XCTAssertEqual(returned.value as? String, draft)
            XCTAssertEqual(probe()["opens"] as? Int, originalOpens,
                           "Changing tabs must keep the terminal stream mounted")
            attach("terminal-return-from-\(section)")
        }
    }

    func testGramDraftSurvivesCompactRegularTransitions() throws {
        try start()
        app.showSidebarIfHidden()
        let gram = try XCTUnwrap(onscreen("Gram", requiringHittable: true))
        gram.tap()
        // The composer is under the dim until the floating sidebar goes away.
        app.dismissOverlaySidebar()
        let draft = "Keep this unsent Gram reply"
        let input = try editor("gram-composer-input")
        input.tap()
        input.typeText(draft)
        XCTAssertEqual(input.value as? String, draft)
        attach("gram-before-layout-transition")

        for layout in ["compact", "regular", "compact", "regular"] {
            transition(layout)
            XCTAssertEqual(try editor("gram-composer-input").value as? String, draft,
                           "Gram draft lost entering \(layout)")
            attach("gram-\(layout)")
        }
    }

    func testGramSearchRemainsEditableAcrossCompactRegularTransitions() throws {
        try start()
        // The search field is the sidebar's: it stays out over the pane for this test.
        app.showSidebarIfHidden()
        try XCTUnwrap(onscreen("Gram", requiringHittable: true)).tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 10))

        let sidebarField = app.textFields["gram-search-field"]
        XCTAssertTrue(sidebarField.exists(within: 5))
        sidebarField.tap()
        sidebarField.typeText("zzzz")
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5))
        XCTAssertTrue(app.staticTexts["clientloop"].gone(within: 5))

        transition("compact")
        let compactField = app.textFields.matching(identifier: "gram-search-field")
        XCTAssertTrue(poll(5, every: 0.1) {
            compactField.allElementsBoundByIndex.contains { $0.isHittableOnScreen }
        })
        let retained = try XCTUnwrap(compactField.allElementsBoundByIndex.first { $0.isHittableOnScreen })
        XCTAssertEqual(retained.value as? String, "zzzz")
        XCTAssertFalse(app.buttons["terminal-find"].exists,
                       "A hidden terminal must not expose controls over Gram")
        XCTAssertTrue(app.staticTexts["No matches"].exists)
        attach("gram-search-compact")

        retained.tap()
        retained.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5))
        // Continue the existing keyboard interaction, without another hit test or tap.
        // Losing focus must fail the exact-query and filtering assertions below.
        app.typeText("zzzz")
        XCTAssertTrue(compactField.matching(NSPredicate(format: "value == %@", "zzzz")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5))

        let toggle = app.buttons["gram-search"]
        XCTAssertTrue(toggle.isHittableOnScreen)
        toggle.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5))
        XCTAssertFalse(compactField.allElementsBoundByIndex.contains { $0.isHittableOnScreen })

        toggle.tap()
        let reopened = compactField.firstMatch
        XCTAssertTrue(reopened.exists)
        reopened.tap()
        reopened.typeText("zzzz")
        XCTAssertEqual(reopened.value as? String, "zzzz")
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5))
        transition("regular")
        XCTAssertEqual(sidebarField.value as? String, "zzzz")
        XCTAssertTrue(sidebarField.waitForHittable(timeout: 5), "The floating sidebar is still out")
        app.buttons["Clear search"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5))
        attach("gram-search-regular")
    }

    /// Unfolding from compact to regular width while Gram is pinned at the bottom must keep
    /// the feed landed so incoming unread caption+file messages settle at the bottom and mark
    /// themselves read (clearing the sidebar Read-all indicator) without scrolling.
    func testGramUnreadAtBottomMarksReadAcrossCompactRegularTransition() throws {
        try start(environment: [
            "HERDR_MOCK_GRAM_BOTTOM_ARRIVAL": "1",
            "HERDR_MOCK_GRAM_BOTTOM_ARRIVAL_MANUAL": "1",
        ])
        // Open Gram in the launch layout, as the sibling tests do, then fold: on the iPad shard
        // no hittable "Gram" section button was found right after switching to compact
        // (mac-evidence j_ff22a4e6f7). Gram stays selected across transitions.
        app.showSidebarIfHidden()
        try XCTUnwrap(onscreen("Gram", requiringHittable: true)).tap()
        // The feed is under the dim until the floating sidebar goes away.
        app.dismissOverlaySidebar()
        transition("compact")

        let initialBottom = app.descendants(matching: .any)["gram-bubble-g1"]
        XCTAssertTrue(initialBottom.exists(within: 10), "initial all-read inbox should load in compact")
        XCTAssertTrue(initialBottom.waitForHittable(timeout: 5),
                      "feed should open pinned at the newest read message in compact")
        XCTAssertFalse(app.descendants(matching: .any)["gram-unread-rule"].exists,
                       "nothing is unread on initial open")

        // Unfold into regular width (split/sidebar layout) before the next poll delivers unread rows.
        transition("regular")
        let deliver = app.buttons["fixture-gram-bottom-arrive"]
        XCTAssertTrue(deliver.waitForHittable(timeout: 5), "manual bottom-arrival trigger should be visible")
        deliver.tap()
        XCTAssertTrue(poll(5, every: 0.1) { (deliver.value as? String) == "released" },
                      "manual bottom-arrival trigger should release mock arrivals")

        let newestArrival = app.descendants(matching: .any)["gram-bubble-gb4"]
        XCTAssertTrue(newestArrival.exists(within: 12),
                      "next poll should deliver the new caption+file messages in regular width")
        XCTAssertTrue(newestArrival.waitForHittable(timeout: 5),
                      "feed pinned at the bottom must settle onto the newest arrival after unfolding")
        XCTAssertFalse(app.buttons["gram-new-messages"].exists,
                       "staying pinned at the bottom must not show the New messages pill")
        // Read all is the sidebar's: while the sidebar is away its absence proves nothing.
        app.showSidebarIfHidden()
        XCTAssertNotNil(app.sidebarToggle("Hide sidebar"), "the sidebar that holds Read all is out")
        let readAll = app.buttons["Read all"].firstMatch
        XCTAssertTrue(poll(8, every: 0.2) { !readAll.exists },
                      "all visible arrivals in regular width must be marked read and clear Read all without scrolling")
        attach("gram-unread-regular-after-unfold")
    }

    /// Pulling the overlay sidebar out from the leading edge must not also trigger the pane's
    /// left-edge back gesture: a short pull springs back with the agent still open, and a full
    /// pull brings the sidebar out over the same open agent.
    func testLeadingEdgePullOpensOverlaySidebarWithoutClosingAgent() throws {
        try start()
        transition("regular")
        let scrim = app.sidebarScrim
        _ = try editor("terminal-reply-input")
        XCTAssertFalse(scrim.exists, "with an agent open the overlay sidebar starts away")

        // Short pull past EdgeSwipeBack's 40 pt threshold but under half the sidebar's travel:
        // slow with a hold so release velocity cannot fling the sidebar open.
        let edge = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 2, dy: app.frame.midY))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 80, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(poll(3, every: 0.1) { !scrim.exists },
                      "a short edge pull should spring back rather than open the sidebar")
        XCTAssertTrue(app.textViews["terminal-reply-input"].waitForHittable(timeout: 5),
                      "the open agent's editor must remain in front after a short edge pull")
        attach("regular-short-edge-pull")

        // Full pull past half the sidebar's travel: the sidebar opens over the same agent.
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 320, dy: 0)))
        XCTAssertTrue(scrim.exists(within: 5), "a full leading-edge pull should open the overlay sidebar")
        attach("regular-full-edge-pull")

        app.dismissOverlaySidebar()
        XCTAssertTrue(app.textViews["terminal-reply-input"].waitForHittable(timeout: 5),
                      "dismissing the sidebar must return to the same open agent")
    }

    /// Reaching Gram outside the sidebar (such as the compact tab bar before unfolding) must
    /// not leave the overlay sidebar out over Gram when entering regular/Duo width. Choosing
    /// Gram from the sidebar's own tab bar must still keep the sidebar open.
    func testUnfoldingOnGramChosenInCompactKeepsOverlaySidebarClosed() throws {
        try start()
        transition("regular")
        let scrim = app.sidebarScrim
        _ = try editor("terminal-reply-input")

        // Close the open agent so the overlay sidebar comes out by itself (empty pane).
        try XCTUnwrap(onscreen("Back", requiringHittable: true)).tap()
        XCTAssertTrue(scrim.exists(within: 5), "closing the agent should bring out the overlay sidebar")

        // Fold to compact and pick Gram from the compact tab bar.
        transition("compact")
        let compactGram: XCUIElement
        if app.tabBars.buttons["Gram"].waitForHittable(timeout: 3) {
            compactGram = app.tabBars.buttons["Gram"]
        } else {
            compactGram = try XCTUnwrap(onscreen("Gram", requiringHittable: true),
                                        "compact tab bar should offer Gram")
        }
        compactGram.tap()
        _ = try editor("gram-composer-input")

        // Unfolding into portrait regular or Duo must show Gram uncovered, not behind the sidebar.
        for layout in ["regular", "duo"] {
            transition(layout)
            XCTAssertFalse(scrim.exists, "\(layout): overlay sidebar must not stay out over Gram after unfolding")
            XCTAssertTrue(app.textViews["gram-composer-input"].waitForHittable(timeout: 5),
                          "\(layout): Gram composer must be directly reachable after unfolding")
            attach("\(layout)-gram-after-compact-pick")
        }

        // Choosing Gram from the sidebar itself still leaves the sidebar open so its search and
        // conversation list stay usable.
        app.showSidebarIfHidden()
        try XCTUnwrap(onscreen("Agents", requiringHittable: true)).tap()
        try XCTUnwrap(onscreen("Gram", requiringHittable: true)).tap()
        XCTAssertTrue(scrim.exists, "choosing Gram from the sidebar should keep the sidebar open")
        XCTAssertTrue(app.textFields["gram-search-field"].waitForHittable(timeout: 5),
                      "Gram's sidebar search should be usable after switching tabs in the sidebar")
    }

    /// Leftward close drags on the sidebar's header and tab bar must still close it when rows
    /// lie scrolled beneath them, and a row left swiped open must not block the close drag once
    /// the Agents list unmounts on a tab change.
    func testOverlaySidebarClosesFromHeaderTabBarAndAfterSwipedRowLeavesScreen() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Overlay sidebar close-drag tests require an iPad viewport")
        }
        app = XCUIApplication.launched(mock: "folders")
        let scrim = app.sidebarScrim
        XCTAssertTrue(scrim.exists(within: 15), "folders launch with no open agent should show the overlay sidebar")
        let enyo = app.descendants(matching: .any)["agent-folder-enyo"]
        XCTAssertTrue(enyo.exists(within: 15) && enyo.waitForHittable(timeout: 5))
        // Open Enyo so the roster extends beneath the bottom tab bar on 13-inch iPad too.
        enyo.tap()
        XCTAssertTrue(app.descendants(matching: .any)["agent-row-w1:p3"].exists(within: 5),
                      "opening the Enyo folder should reveal its member rows")

        // Scroll rows up underneath the floating Agents header, then drag left on the header.
        let scroll = app.scrollViews["agent-roster-scroll"]
        let panelFrame = scroll.frame
        scroll.swipeUp(velocity: .slow)
        let hide = try XCTUnwrap(onscreen("Hide sidebar", requiringHittable: true))
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let headerPoint = origin.withOffset(CGVector(dx: panelFrame.midX, dy: hide.frame.midY))
        headerPoint.press(forDuration: 0.05, thenDragTo: headerPoint.withOffset(CGVector(dx: -panelFrame.width, dy: 0)))
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists },
                      "dragging left on the header must close the sidebar even with rows scrolled beneath")
        attach("folders-sidebar-closed-from-header")

        // Reopen, scroll back to the top so rows sit underneath the bottom tab bar, verify an
        // agent row covers the drag start point, then drag left on the tab bar.
        app.showSidebarIfHidden()
        XCTAssertTrue(scrim.exists(within: 5))
        let vetrina = app.descendants(matching: .any)["agent-row-w1:p2"]
        for _ in 0..<3 where !vetrina.isHittableOnScreen {
            scroll.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(vetrina.waitForHittable(timeout: 5), "scrolling back to the top should bring vetrina into view")
        let settingsTab = try XCTUnwrap(onscreen("Settings", requiringHittable: true))
        let tabBarStart = CGPoint(x: settingsTab.frame.midX, y: settingsTab.frame.midY)
        let agentRows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier MATCHES %@", "^agent-row-w[0-9]+:p[0-9]+$"))
            .allElementsBoundByIndex
        XCTAssertTrue(agentRows.contains { $0.frame.contains(tabBarStart) },
                      "a swipeable agent row must lie beneath the tab-bar drag start point")
        let tabBarPoint = origin.withOffset(CGVector(dx: tabBarStart.x, dy: tabBarStart.y))
        tabBarPoint.press(forDuration: 0.05, thenDragTo: tabBarPoint.withOffset(CGVector(dx: -panelFrame.width, dy: 0)))
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists },
                      "dragging left on the tab bar must close the sidebar even with rows beneath")
        attach("folders-sidebar-closed-from-tab-bar")

        // Reopen, swipe a row open, switch to Gram (unmounting the Agents list), and drag left.
        app.showSidebarIfHidden()
        XCTAssertTrue(scrim.exists(within: 5))
        XCTAssertTrue(vetrina.waitForHittable(timeout: 5))
        let star = app.descendants(matching: .any)["agent-swipe-star"]
        for _ in 0..<3 where !star.exists {
            vetrina.swipeLeft()
            _ = star.exists(within: 2)
        }
        XCTAssertTrue(star.waitForHittable(timeout: 3), "swiping vetrina left should reveal its actions")

        try XCTUnwrap(onscreen("Gram", requiringHittable: true)).tap()
        XCTAssertTrue(app.textFields["gram-search-field"].exists(within: 5),
                      "tapping Gram in the sidebar should switch to Gram's sidebar")
        let gramEmpty = origin.withOffset(CGVector(dx: panelFrame.midX, dy: app.frame.minY + app.frame.height * 0.7))
        gramEmpty.press(forDuration: 0.05, thenDragTo: gramEmpty.withOffset(CGVector(dx: -panelFrame.width, dy: 0)))
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists },
                      "a row left swiped open on Agents must not disable the sidebar's close drag on Gram")
        attach("folders-sidebar-closed-on-gram-after-swipe")
    }
}
