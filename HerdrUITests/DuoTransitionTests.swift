import XCTest
import UIKit

/// One running home tree crosses the cover/inner layout boundary; no app relaunch.
final class DuoTransitionTests: TerminalInteractionTestCase {
    private func start() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Needs room for the regular layout and a 390-point compact viewport")
        }
        launch("resize", environment: ["HERDR_LAYOUT_TRANSITIONS": "1"])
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
            candidates.allElementsBoundByIndex.contains { $0.isHittable }
        })
        return try XCTUnwrap(candidates.allElementsBoundByIndex.first { $0.isHittable })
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

    /// The unfolded phone's window (regular width in 669 pt): the sidebar floats over the pane,
    /// as Messages' does, instead of narrowing it. Opening it leaves the pane exactly where it
    /// was and dims it; a tap on the dimmed pane puts the sidebar away, and so does choosing an
    /// agent in it.
    func testDuoSidebarFloatsOverThePaneWithoutMovingIt() throws {
        try start()
        transition("duo")
        _ = try editor("terminal-reply-input")
        let scrim = app.descendants(matching: .any)["sidebar-scrim"]
        let bravo = app.descendants(matching: .any)["agent-row-ix:b"]
        XCTAssertFalse(scrim.exists, "With an agent open the sidebar starts away")
        let show = try XCTUnwrap(onscreen("Show sidebar", requiringHittable: true),
                                 "The pane header offers the sidebar")
        let before = paneFrames()
        attach("duo-sidebar-closed")

        show.tap()
        XCTAssertTrue(scrim.exists(within: 5), "The pane dims under the sidebar")
        XCTAssertTrue(bravo.waitForHittable(timeout: 5), "The roster comes out over the pane")
        bravo.waitForSettledFrame()
        XCTAssertNotNil(onscreen("Hide sidebar", requiringHittable: true), "The sidebar offers to go away")
        XCTAssertEqual(paneFrames(), before, "Opening the sidebar must not move or narrow the pane")
        attach("duo-sidebar-open")

        // A tap on the dimmed pane, past the panel, puts it away.
        scrim.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists }, "A tap outside closes the sidebar")
        XCTAssertNotNil(onscreen("Show sidebar", requiringHittable: true), "The pane's own toggle is back")
        XCTAssertFalse(bravo.isHittable, "The roster has left the screen")
        XCTAssertEqual(paneFrames(), before, "Closing the sidebar must not move the pane")
        attach("duo-sidebar-tapped-away")

        // Choosing an agent fronts it and puts the sidebar away.
        try XCTUnwrap(onscreen("Show sidebar", requiringHittable: true)).tap()
        XCTAssertTrue(bravo.waitForHittable(timeout: 5))
        bravo.tap()
        XCTAssertTrue(poll(5, every: 0.1) { !scrim.exists }, "Choosing an agent closes the sidebar")
        XCTAssertTrue(poll(5, every: 0.1) { (self.probe()["pane"] as? String) == "ix:b" },
                      "The chosen agent is in the pane: \(probe())")
        attach("duo-sidebar-picked-agent")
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
            try XCTUnwrap(onscreen(section, requiringHittable: true)).tap()
            XCTAssertFalse(app.buttons["terminal-find"].exists,
                           "The covered terminal must not expose controls over \(section)")
            try XCTUnwrap(onscreen("Agents", requiringHittable: true)).tap()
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
        let gram = try XCTUnwrap(onscreen("Gram", requiringHittable: true))
        gram.tap()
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
            compactField.allElementsBoundByIndex.contains { $0.isHittable }
        })
        let retained = try XCTUnwrap(compactField.allElementsBoundByIndex.first { $0.isHittable })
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
        XCTAssertTrue(toggle.isHittable)
        toggle.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5))
        XCTAssertFalse(compactField.allElementsBoundByIndex.contains { $0.isHittable })

        toggle.tap()
        let reopened = compactField.firstMatch
        XCTAssertTrue(reopened.exists)
        reopened.tap()
        reopened.typeText("zzzz")
        XCTAssertEqual(reopened.value as? String, "zzzz")
        XCTAssertTrue(app.staticTexts["No matches"].exists(within: 5))
        transition("regular")
        XCTAssertEqual(sidebarField.value as? String, "zzzz")
        XCTAssertTrue(sidebarField.isHittable)
        app.buttons["Clear search"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["clientloop"].exists(within: 5))
        attach("gram-search-regular")
    }
}
