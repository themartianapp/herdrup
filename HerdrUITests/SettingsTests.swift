import XCTest
import UIKit

/// Receipts for the Settings switches that change how the app treats data it did not
/// author. The DEFAULT of the JavaScript switch is pinned on Linux
/// (`WebViewPolicyTests.testJavaScriptIsOffUntilTheSettingIsTurnedOn`), because
/// `@AppStorage` survives between simulator launches, so a UI test cannot honestly
/// claim to observe a fresh install.
final class SettingsTests: XCTestCase {
    func testCompactSettingsSurviveResizeAndResume() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Exercises the iPad split-to-compact transition")
        }
        continueAfterFailure = false
        let app = XCUIApplication.launched(mock: "list")
        restoreFullScreenAfterTest(app)
        XCTAssertTrue(app.buttons["Settings"].firstMatch.exists(within: 15))
        let window = app.windows.firstMatch
        let initialSize = window.frame.size
        if window.frame.width > 600 {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.997, dy: 0.997))
                .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.65)))
        }
        // Check process state before queries/activate can relaunch a crashed app.
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        window.waitForSettledFrame()
        attach(app, "settings-first-settled-width-\(Int(window.frame.width))")
        // iPadOS can settle a corner drag out of full screen at a system window size just over
        // 600 pt (CI run 39966934030 stopped at 613 pt, #491), so Settings would never be
        // compact. Drag this window's own corner once more, to 480 pt from its left edge.
        if window.frame.width >= 600 {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.997, dy: 0.997))
                .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: 480, dy: window.frame.height - 20)))
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
            window.waitForSettledFrame()
        }
        XCTAssertLessThan(window.frame.width, 600, "The regression must exercise compact Settings")
        app.buttons["Settings"].firstMatch.tap()
        let machines = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Machines")).firstMatch
        XCTAssertTrue(machines.exists(within: 5))
        // Each check follows a navigation or a resume, and an element exists before the
        // push/pop animation settles; check hittability once it settles (failed after Back
        // on CI for #587 and #594, and #611 run 41702793698, with the card on screen).
        XCTAssertTrue(machines.waitForHittable(timeout: 5))
        XCUIDevice.shared.press(.home)
        XCTAssertNotEqual(app.state, .notRunning, "Settings must not crash during the Home transition")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(machines.exists(within: 5))
        XCTAssertTrue(machines.waitForHittable(timeout: 5))
        machines.tap()
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.exists(within: 5))
        XCTAssertTrue(back.waitForHittable(timeout: 5))
        attach(app, "settings-compact-resumed-width-\(Int(window.frame.width))")
        back.tap()
        XCTAssertTrue(machines.exists(within: 5))
        XCTAssertTrue(machines.waitForHittable(timeout: 5), "Settings must be reachable again after Back")
        // iPadOS resizes this floating window around its centre: a 275-point handle
        // movement widened 375 to 915, moving both edges. Request half the width delta.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.997, dy: 0.997))
            .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: (window.frame.width + 650) / 2,
                                     dy: window.frame.height)))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        window.waitForSettledFrame()
        XCTAssertGreaterThanOrEqual(window.frame.width, 600)
        XCTAssertLessThan(window.frame.width, 800)
        XCTAssertTrue(machines.exists(within: 5))
        XCTAssertTrue(machines.isHittableOnScreen, "Narrow regular width must keep Settings navigation reachable")
        attach(app, "settings-narrow-regular-width-\(Int(window.frame.width))")
        // Returning to full width must preserve that navigation too.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.997, dy: 0.997))
            .press(forDuration: 0.3, thenDragTo: window.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: max(initialSize.width, 900) - 50,
                                     dy: max(initialSize.height, 700) - 50)))
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        window.waitForSettledFrame()
        XCTAssertGreaterThanOrEqual(window.frame.width, 800,
                                    "The final resize must leave the narrow regular-width range")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.exists(within: 5))
        XCTAssertTrue(settings.isHittableOnScreen)
        XCTAssertTrue(machines.exists(within: 5))
        XCTAssertTrue(machines.isHittableOnScreen)
        attach(app, "settings-expanded-width-\(Int(window.frame.width))")
    }


    /// The switch exists and its explanation tracks it: with script ON the row must say
    /// scripts will run, with it OFF that they are ignored. A reader flipping this is
    /// loosening how an attachment somebody else wrote gets rendered, so the screen has
    /// to state which of the two it is doing — silently changing is the failure.
    ///
    /// Drives both directions from whatever state the simulator was left in, and leaves
    /// it OFF, so neither the assertion nor a later test depends on run order.
    ///
    /// The row above it in the same group, Instant typing, is launched holding a stored value
    /// no version wrote: the menu picker must read its fallback, Auto (the default the runtime
    /// uses too, `PredictiveEchoSetting`), and the open menu with Auto checked is attached as
    /// the receipt for that checkmark (#1052 review). The argument domain only overrides the
    /// read for this launch, and the menu is closed without choosing (choosing Auto would run
    /// the real setter and could overwrite a stored preference), so nothing is left behind.
    func testJavaScriptPreviewSwitchFlipsAndExplainsItself() throws {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "settings"
        app.launchArguments += ["-predictiveEcho", "no-such-mode"]
        app.launch()

        // Proposal B (#572): the switch is an inline row of the root's Preferences group,
        // its explanation the row's subtitle.
        let heading = app.staticTexts["PREFERENCES"]
        XCTAssertTrue(heading.exists(within: 10), "Settings should carry a Preferences group")

        let typing = app.buttons["settings-instant-typing"]
        for _ in 0..<8 where !typing.isHittableOnScreen { app.swipeUp() }
        XCTAssertTrue(typing.waitForHittable(timeout: 5), "Preferences should offer Instant typing")
        XCTAssertEqual(typing.value as? String, "Auto", "an unknown stored value must read as the default")
        let menuContainer = try XCTUnwrap(MenuContainer.open(by: typing, in: app), "Instant typing should open a menu")
        // The menu's Auto, found as testAgentFinishesOffersOnlyMyRequestsWithAFallbackNote finds
        // its items: not the picker, not a static text.
        let auto = app.descendants(matching: .any).matching(NSPredicate(
            format: "label == 'Auto' AND identifier != 'settings-instant-typing' AND elementType != %lu",
            XCUIElement.ElementType.staticText.rawValue)).firstMatch
        XCTAssertTrue(auto.waitForHittable(timeout: 5), "the menu should offer Auto")
        auto.waitForSettledFrame()
        attach(app, "settings-instant-typing-unknown-value-menu")
        // The open menu's container: the smallest collection view holding that Auto (the
        // Settings list is one too, and may hold it geometrically).
        let menu = try XCTUnwrap(app.collectionViews.allElementsBoundByIndex
            .filter { $0.frame.contains(auto.frame) }
            .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height },
            "the open menu should be a collection view around Auto")
        // Where the menu shows: its items' extent. The container reports its content height
        // (874 pt for three items on an iPhone 18 Pro), so its own frame cannot say which side
        // of the row the menu opened on.
        let shown = menu.buttons.allElementsBoundByIndex.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        XCTAssertFalse(shown.isNull, "the open menu should show its items")
        // Close it without choosing: tap the backdrop beyond the menu, on the far side of the
        // row from it (a tap there reaches the dismissing backdrop, not the menu or the control
        // under it). Screen points, converted to the app's own coordinates.
        let screen = app.frame, picker = typing.frame
        let y = shown.midY > picker.midY
            ? (screen.minY + min(picker.minY, shown.minY)) / 2     // menu below the row: above both
            : (max(picker.maxY, shown.maxY) + screen.maxY) / 2     // menu above the row: below both
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: screen.midX - screen.minX, dy: y - screen.minY)).tap()
        XCTAssertTrue(menuContainer.waitForClosed(), "tapping outside should close the menu")
        XCTAssertTrue(auto.waitForNotHittable(timeout: 5), "the menu's Auto should be gone with it")
        XCTAssertEqual(typing.value as? String, "Auto", "closing the menu must not change the choice")

        let row = app.staticTexts["Run JavaScript in previews"]
        XCTAssertTrue(row.exists(within: 10))
        var scrolls = 0
        while !app.frame.contains(row.frame), scrolls < 8 {
            app.swipeUp()
            scrolls += 1
        }

        let willRun = app.staticTexts.containing(
            NSPredicate(format: "label CONTAINS[c] %@", "will run")).firstMatch

        if !willRun.exists { row.tap() }
        XCTAssertTrue(willRun.exists(within: 5),
                      "turning the switch on must say scripts will run")

        row.tap()
        XCTAssertTrue(willRun.waitForNonExistence(timeout: 5),
                      "and the warning must go when it is off")
    }

    /// THE BEHAVIOUR, not the copy: a received document whose script rewrites the page
    /// is rendered by the shipping viewer, and what the page ends up SAYING is the
    /// answer. With the switch off the script must not have run, in the page or in its
    /// `<iframe srcdoc>`.
    ///
    /// With script off WebKit leaves the srcdoc frame EMPTY (the frame box draws, its
    /// document does not: mac-evidence j_e88f8fcf, #1069), so this direction cannot also
    /// show the frame rendering; the switch-on test below does.
    ///
    /// The value is forced through the argument domain rather than left to whatever a
    /// previous run on this simulator stored, so each direction is deterministic. The
    /// DEFAULT — an absent key — is pinned on Linux, where a fresh `UserDefaults` suite
    /// can actually be created.
    func testAPreviewedScriptDoesNotRunWhenTheSwitchIsOff() {
        let app = launchPreview(javaScript: false)
        XCTAssertTrue(app.webViews.staticTexts["script did not run"].exists(within: 20),
                      "the document must render unexecuted")
        XCTAssertFalse(app.webViews.staticTexts["script ran"].exists,
                       "and the script must not have rewritten it")
        XCTAssertFalse(app.webViews.staticTexts["frame script ran"].exists,
                       "and the frame's script must stay off with the switch")
    }

    /// And the switch has to actually reach the viewer: with it on, the same document
    /// rewrites itself, frame included. Without this direction the test above would pass
    /// just as well against a viewer that ignored the setting entirely.
    func testAPreviewedScriptRunsWhenTheSwitchIsOn() {
        let app = launchPreview(javaScript: true)
        XCTAssertTrue(app.webViews.staticTexts["script ran"].exists(within: 20),
                      "turning the switch on must let the document's script run")
        XCTAssertTrue(app.webViews.staticTexts["frame script ran"].exists(within: 10),
                      "and the script in its srcdoc frame")
        XCTAssertTrue(app.webViews.staticTexts["secure context true"].exists(within: 10),
                      "the document must be a secure context, or WebGPU and other modern APIs are missing")
    }

    private func launchPreview(javaScript: Bool) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "htmlpreview"
        app.launchArguments += ["-previews.javascript", javaScript ? "YES" : "NO"]
        app.launch()
        return app
    }
    /// THE DISCORD ROW RENDERS IN THE REAL SETTINGS SCREEN, which is the half a font test
    /// cannot reach.
    ///
    /// The icon is Discord's official asset from an imageset, so there is no font glyph
    /// left to assert on — an earlier font test pinning U+F1FF was deleted with the glyph
    /// it covered, since a test that pins something the app no longer draws is worse than
    /// no test. What remains worth proving is that this row is BUILT and REACHABLE, which
    /// only the real screen can answer: this drives the shipping `SettingsView` under the
    /// settings mock and asserts the row exists, sits ON SCREEN, and announces itself as
    /// Discord.
    ///
    /// A missing asset is NOT detectable here: SwiftUI renders an absent `Image("…")` as
    /// empty space inside the same element tree, and the chip is `accessibilityHidden`, so
    /// no query can see it. The attached screenshot is the only evidence for the mark
    /// itself, which is why it is attached unconditionally.
    ///
    /// GEOMETRY, NOT `isHittable`, and not `exists` as a scroll condition. In an eager
    /// `VStack` inside a `ScrollView`, `exists` is true for nodes below the fold, so a
    /// loop keyed on it can swipe zero times and then interrogate a row parked outside the
    /// viewport — where this repo has already documented `isHittable` raising "Activation
    /// point invalid" rather than answering false (see `TerminalInteractionTestCase`).
    /// So the loop scrolls until the row's frame lies inside the app frame, and that
    /// containment IS the assertion.
    ///
    /// It deliberately does NOT tap: the tap hands off to Safari, and asserting on another
    /// app's state would be a receipt about `SafariViewController`. The invite is a single
    /// constant, so a tap proves nothing that reading it does not.
    ///
    /// The glyph's appearance stays unverifiable here for an honest reason: XCUITest
    /// cannot read a rendered outline, so the mark and a missing-glyph box are the same
    /// element tree. The screenshot is attached for a human to judge.
    func testTheDiscordRowIsPresentAndOnScreen() {
        let app = XCUIApplication.launched(mock: "settings")

        let row = app.buttons["settings-discord"]
        guard row.exists(within: 15) else {
            return XCTFail("Settings should build the Discord row in its ABOUT section")
        }
        // Scroll on CONTAINMENT, not existence: the row can exist below the fold.
        var scrolls = 0
        while !app.frame.contains(row.frame), scrolls < 10 {
            app.swipeUp()
            scrolls += 1
        }

        attach(app, "settings-about-discord")

        XCTAssertTrue(
            app.frame.contains(row.frame),
            "the Discord row never came fully on screen after \(scrolls) swipes (row \(row.frame), app \(app.frame))")
        XCTAssertTrue(
            row.label.contains("Discord"),
            "the row must announce itself as Discord, not read out a private-use codepoint (got: \(row.label))")
    }


    /// GEOMETRY, because the defect was geometric and every text assertion passed
    /// through it. An exhausted account that also reports usage — the common case, since
    /// reaching 100% is what exhausts it — put the meters and the status pill on one
    /// line. `Text("exhausted")` had no line limit, so it wrapped to one letter per
    /// line into a ~9-line red capsule that doubled the row height, and the width it
    /// claimed squeezed "Claude Pro (personal)" down to "C…".
    ///
    /// Accessibility labels are unaffected by truncation, so a `staticTexts["..."]`
    /// existence check reports success on the broken layout. What separates the two is
    /// the rendered FRAME: the pill's height, and the label's width.
    ///
    /// The mock's `acc-claude-2` is exactly this case (active false, both windows at
    /// 100%), which is why this is checkable at all.
    func testAnExhaustedAccountRowKeepsItsShape() {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "settings"
        // TEXT SCALE PINNED. `ui.fontScale` is @AppStorage and survives between simulator
        // launches, so without this the measurements below depend on whatever a previous
        // run left behind — at scale 1.2 the same correct layout measures 0.136.
        app.launchArguments += ["-ui.fontScale", "1.0"]
        app.launch()

        let accountsRow = app.staticTexts["Accounts"]
        XCTAssertTrue(accountsRow.exists(within: 15), "Settings should list Accounts")
        accountsRow.tap()

        let pill = app.staticTexts["exhausted"].firstMatch
        XCTAssertTrue(pill.exists(within: 10), "the exhausted account must show its status")

        let exhaustedRow = app.staticTexts["Claude Pro (personal)"]
        XCTAssertTrue(exhaustedRow.exists(within: 5))

        // THE PILL MUST BE ONE LINE, expressed against a known single line of text rather
        // than a point constant. The bug wrapped "exhausted" to one letter per line into a
        // ~9-line capsule; the label beside it is always one line, so a pill more than
        // three label-heights tall is wrapped whatever the device or text size.
        XCTAssertLessThan(
            pill.frame.height, exhaustedRow.frame.height * 3,
            """
            the pill is \(pill.frame.height)pt against a \(exhaustedRow.frame.height)pt             single-line label, so it wrapped instead of keeping its intrinsic width.
            """)

        // COMPARE THE TWO ROWS, not the window. Fourth calibration of this gate, and the
        // first that is device-free — because a share-of-window gate CANNOT work: the
        // name saturates at its 136.25pt intrinsic width, so the correct layout's share
        // falls as 1/W and goes red above ~505pt. The review measured the correct layout
        // at 0.183 on a 744pt iPad and 0.132 at 1032pt — the iPad Pro 13-inch the device
        // suite deliberately selects — and at 320pt iPad Slide Over. My width-bucket table
        // passed every phone and would have failed every iPad.
        //
        // The two labels this test already holds are enough — with ONE premise, which is
        // now asserted rather than assumed.
        //
        // `acc-claude-2` carries no resets_at, so its meter has no reset hint and its row
        // is identical in the correct layout and in the `mid` one (125.80pt cluster in
        // both). That is what makes it usable as a yardstick. Two honest caveats the
        // review established:
        //
        //  * it is NOT invariant in the `base` layout (158.71pt there, because the status
        //    sat beside the meters and the pill compressed this row too). The gate still
        //    catches `base` on phones, but because BOTH rows compress and the name
        //    compresses harder — 20.40pt against 68.29pt at 375pt — not because the
        //    denominator held still.
        //  * if that fixture ever gains a resets_at — the production-NORMAL case for an
        //    exhausted account — the yardstick compresses too and the ratio rises to
        //    ~1.08, which would BLIND this gate silently. So the premise is pinned below:
        //    the yardstick's readout must be exactly "100% · weekly", with no hint.
        //
        // Executed ratios of name / yardstick:
        //
        //   correct  0.842 … 0.886 across 375-440pt, and 0.871 at 820 and 1032
        //   mid      0.379 … 0.661   (readout rigid)
        //   base     0.202 … 0.546   (the reported bug)
        //
        // 0.70 rather than the 0.75 the review suggested: if SwiftUI's minimum for the
        // truncating hint is the longest word rather than one ellipsis cell, the correct
        // ratio at 375pt is 0.711, which 0.75 would fail. 0.70 survives both models.
        //
        // The margin against `mid` at 440pt is only 0.92 of one IBM Plex Mono cell, so it
        // depends on the mock's reset hint staying two tokens long. That is exactly why
        // the premise assertion below exists: a fixture change breaks the test loudly
        // instead of quietly disarming it.
        //
        // Above ~472pt all three layouts converge, which is honest: nothing truncates
        // there, so there is no defect to detect.
        XCTAssertTrue(
            app.staticTexts["100% · weekly"].exists(within: 5),
            """
            the yardstick row's readout is not exactly "100% · weekly" any more, so \
            `acc-claude-2` has gained a reset hint and the ratio gate below is no longer \
            discriminating — re-derive it before trusting a green result.
            """)

        // NAMES, not "widest"/"short": at 15pt Geist-SemiBold "Claude Max (work)" is
        // 136.25pt and "Claude Pro (personal)" is 156.38pt, so the row this gate measures
        // is the NARROWER of the two and a fully healthy render tops out at 0.871.
        let measuredName = app.staticTexts["Claude Max (work)"]
        XCTAssertTrue(measuredName.exists(within: 5))
        let yardstick = exhaustedRow
        let ratio = measuredName.frame.width / yardstick.frame.width
        XCTAssertGreaterThan(
            ratio, 0.70,
            """
            "Claude Max (work)" rendered at \(Int(ratio * 100))% of the unsqueezed \
            "Claude Pro (personal)" row (\(measuredName.frame.width)pt vs \
            \(yardstick.frame.width)pt, healthy ceiling 87%), so the trailing cluster \
            squeezed the name column — this is what showed as "C…".
            """)

        // THE WINDOW LABEL MUST SURVIVE. An earlier fix let the readout absorb the whole
        // deficit, so both meters truncated to "42% · 5…" / "68% · w…" and a stacked pair
        // became indistinguishable — worse than a short name. The window token is what
        // tells them apart, so assert it rendered.
        XCTAssertTrue(
            app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "weekly"))
                .firstMatch.exists(within: 5),
            "the weekly meter lost its window label, so two stacked meters cannot be told apart")
    }

    /// THE MACHINE'S ANSWER REACHES THE SCREEN. The notify card used to say "Push needs the
    /// herdr fork" whatever the daemon could do; it now renders `notifications.status`. Each
    /// launch picks the mock daemon's answer through `HERDR_MOCK_PUSH_STATE`, including a
    /// daemon too old to know the method (`legacy`), which must ask for an update rather than
    /// fall back to a generic line.
    func testNotificationsShowWhatThisMachineCanDo() {
        let cases: [(state: String, title: String)] = [
            ("relay_ready", "Notifications are on"),
            ("unconfigured", "This machine can't send notifications yet"),
            ("off", "Notifications are turned off in Herdr on this machine"),
            ("legacy", "Update Herdr on this machine to get notifications"),
        ]
        for (state, title) in cases {
            let app = XCUIApplication.launched(mock: "settings", environment: ["HERDR_MOCK_PUSH_STATE": state])

            let manage = app.staticTexts["Notifications"].firstMatch
            XCTAssertTrue(manage.exists(within: 15), "Settings should list Notifications")
            manage.tap()

            let row = app.staticTexts[title]
            // The row sits under the four toggles; bring it into view before judging it.
            var scrolls = 0
            while scrolls < 6 {
                if row.exists(within: 3), app.frame.contains(row.frame) { break }
                app.swipeUp()
                scrolls += 1
            }

            attach(app, "settings-push-\(state)")

            XCTAssertTrue(row.exists, "\(state): expected \"\(title)\"")
            XCTAssertFalse(app.staticTexts["Push needs the herdr fork"].exists,
                           "\(state): the old unconditional line is still shown")
            app.terminate()
        }
    }

    /// "An agent finishes" is Off / Only my requests / Always (owner decision 2026-11-06). On a
    /// herdr without `turn_origin` (the plain mock), Only my requests says it falls back to every
    /// finished turn; with it (`HERDR_MOCK_TURN_ORIGIN`), no note. Ends on Off, the default.
    /// Every touch-down redraws Settings, and each choice still takes a single tap.
    func testAgentFinishesOffersOnlyMyRequestsWithAFallbackNote() {
        for turnOrigin in [false, true] {
            // Every tap also redraws Settings (HERDR_REDRAW_ON_TOUCH), as a load landing
            // mid-tap does: a menu rebuilt by that redraw used to drop the tap on a choice.
            var environment = ["HERDR_REDRAW_ON_TOUCH": "1"]
            if turnOrigin { environment["HERDR_MOCK_TURN_ORIGIN"] = "1" }
            let app = XCUIApplication.launched(mock: "settings", environment: environment)
            let manage = app.staticTexts["Notifications"].firstMatch
            XCTAssertTrue(manage.exists(within: 15), "Settings should list Notifications")
            manage.tap()
            // By identifier, whatever type it reads as: a button with a menu can read as a
            // PopUpButton or a Button, depending on the attributes XCTest asks for.
            let picker = app.descendants(matching: .any)["settings-notify-finishes"].firstMatch
            XCTAssertTrue(picker.exists(within: 10), "\"An agent finishes\" should be a picker")

            // An option of the open menu, as a button or a menu item: never the picker itself,
            // nor the text of its label, which reads the current choice while the menu is shut.
            func item(_ option: String) -> XCUIElement {
                app.descendants(matching: .any).matching(NSPredicate(
                    format: "label == %@ AND identifier != %@ AND elementType != %lu",
                    option, "settings-notify-finishes", XCUIElement.ElementType.staticText.rawValue
                )).firstMatch
            }

            func choose(_ option: String) {
                XCTAssertTrue(picker.waitForHittable(timeout: 10), "the picker should be tappable")
                picker.tap()
                // Tap the item once the menu has settled: it exists, is hittable and its frame
                // held still between two reads (the menu animates in).
                let choice = item(option)
                var lastFrame = CGRect.null
                // Frame before hittability: on an item still animating in, `isHittable`
                // records a failure instead of answering false.
                XCTAssertTrue(poll(5, every: 0.2) {
                    guard choice.isHittableOnScreen else { return false }
                    defer { lastFrame = choice.frame }
                    return choice.frame == lastFrame
                }, "the menu should offer \(option)")
                for other in ["Off", "Only my requests", "Always"] {
                    XCTAssertTrue(item(other).exists(within: 5), "the menu should offer \(other)")
                }
                // The open menu, its current choice checked, in the result bundle (#1046).
                attach(app, "settings-notify-finishes-menu-open-\(turnOrigin ? "turn-origin" : "fallback")-to-\(option)")
                // One tap chooses. A SwiftUI Menu dropped it when a new menu was pushed into the
                // open one at that moment: the item lit up and the menu stayed open, and the
                // retry this replaces tapped the picker's spot, the open menu's Off row (16 of
                // 62 jobs to 2 Dec 2026). The picker is a StablePickerMenu now.
                choice.tap()
                _ = poll(10, every: 0.3) { picker.value as? String == option }
                XCTAssertEqual(picker.value as? String, option, "one tap on \(option) should choose it")
            }

            choose("Only my requests")
            let note = app.staticTexts["settings-notify-finishes-fallback"]
            if turnOrigin {
                XCTAssertFalse(note.exists(within: 3), "a herdr with turn origins filters: no fallback note")
            } else {
                XCTAssertTrue(note.exists(within: 10), "without turn origins the row says it falls back")
            }
            attach(app, "settings-notify-finishes-\(turnOrigin ? "turn-origin" : "fallback")")
            choose("Always")
            XCTAssertFalse(note.exists, "the note is only for Only my requests")
            choose("Off")
            app.terminate()
        }
    }

    /// PROPOSAL B's SUGGESTIONS (#572): an update waiting and an exhausted account show as
    /// rows under the machine card, each with its count, and each opens the page that acts
    /// on it. The `serverupdate` mock offers herdr 0.9.5 to a 0.9.3 mac-mini, and its
    /// accounts are the shared fixture, where `acc-claude-2` ("Claude Pro (personal)") is
    /// exhausted. Without the suggestions group neither identifier exists; a row wired to
    /// the wrong page fails on the page title it lands on.
    func testSuggestionsShowUpdateAndExhaustedAccountAndOpenTheirPages() {
        let app = XCUIApplication.launched(mock: "serverupdate", environment: ["HERDR_MOCK_UPDATE": "available"])
        let settingsTab = app.tabBars.buttons["Settings"].exists
            ? app.tabBars.buttons["Settings"] : app.buttons["Settings"].firstMatch
        XCTAssertTrue(settingsTab.exists(within: 15))
        settingsTab.tap()

        let card = app.buttons["settings-machine-card"]
        XCTAssertTrue(card.exists(within: 15), "the machine card should lead Settings")
        XCTAssertTrue(card.label.contains("mac-mini"), "the card names the machine (got \(card.label))")

        let update = app.buttons["settings-suggestion-update"]
        XCTAssertTrue(update.exists(within: 15), "an available herdr update is a suggestion")
        XCTAssertTrue(update.label.contains("Update herdr to 0.9.5"), "got \(update.label)")
        let exhausted = app.buttons["settings-suggestion-exhausted"]
        XCTAssertTrue(exhausted.exists(within: 15), "an exhausted account is a suggestion")
        XCTAssertTrue(exhausted.label.contains("Claude Pro (personal)"), "got \(exhausted.label)")
        XCTAssertGreaterThan(exhausted.frame.minY, update.frame.minY, "the update leads, the account follows")
        XCTAssertGreaterThan(update.frame.minY, card.frame.maxY, "suggestions sit under the machine card")
        attach(app, "settings-b-suggestions")

        // The update opens Machines, where the shipped update card waits.
        update.tap()
        XCTAssertTrue(app.staticTexts["server-update-title"].firstMatch.exists(within: 15),
                      "the update suggestion should open Machines and its update card")
        XCTAssertTrue(app.staticTexts["Machines"].firstMatch.exists)
        attach(app, "settings-b-machines")

        // Back to the root (iPhone) — on the iPad the sidebar stays beside the detail.
        if UIDevice.current.userInterfaceIdiom != .pad {
            let back = app.buttons["Back"].firstMatch
            XCTAssertTrue(back.exists(within: 5))
            back.tap()
        }
        XCTAssertTrue(exhausted.exists(within: 10))
        exhausted.tap()
        XCTAssertTrue(app.staticTexts["ACCOUNTS"].exists(within: 10),
                      "the exhausted suggestion should open Accounts")
        XCTAssertTrue(app.staticTexts["exhausted"].firstMatch.exists(within: 10),
                      "Accounts should show the exhausted account's status")
        attach(app, "settings-b-accounts")
    }

    /// Settings › Preferences › Voice opens cleanly, toggles between On-device and BYOK OpenRouter,
    /// reveals the Keychain API key field and model picker only when OpenRouter is selected, and
    /// restores On-device before exit so subsequent tests keep a clean simulator default.
    func testVoiceSettingsSwitchesEngineAndShowsOpenRouterControls() {
        let app = XCUIApplication.launched(mock: "settings")
        let voiceRow = app.buttons["settings-voice"].firstMatch
        XCTAssertTrue(voiceRow.exists(within: 10), "Settings › Preferences should include the Voice row")
        var scrolls = 0
        while !app.frame.contains(voiceRow.frame), scrolls < 8 {
            app.swipeUp()
            scrolls += 1
        }
        voiceRow.tap()

        let onDevice = app.buttons["voice-engine-on_device"].firstMatch
        let openRouter = app.buttons["voice-engine-openrouter"].firstMatch
        XCTAssertTrue(onDevice.exists(within: 10), "Voice page should offer On-device engine")
        XCTAssertTrue(openRouter.exists(within: 10), "Voice page should offer OpenRouter engine")
        XCTAssertTrue(app.textViews["voice-dictionary-field"].exists || app.textFields["voice-dictionary-field"].exists,
                      "Voice page should offer the personal dictionary field")
        let djiToggle = app.descendants(matching: .any)["voice-dji-mic-toggle"].firstMatch
        XCTAssertTrue(djiToggle.exists(within: 5), "Voice page should offer the DJI Mic opt-in toggle")
        XCTAssertEqual(djiToggle.value as? String, "0", "DJI Mic trigger must be off by default")
        attach(app, "settings-voice-on-device")

        openRouter.tap()
        let keyField = app.secureTextFields["voice-openrouter-key"].firstMatch
        let plainKeyField = app.textFields["voice-openrouter-key"].firstMatch
        XCTAssertTrue(keyField.exists(within: 5) || plainKeyField.exists(within: 5),
                      "Selecting OpenRouter should reveal the API key field")
        let modelButton = app.buttons["voice-openrouter-model"].firstMatch
        XCTAssertTrue(modelButton.exists(within: 5),
                      "Selecting OpenRouter should reveal the model picker")
        XCTAssertTrue(modelButton.waitForHittable(timeout: 5),
                      "Model picker should settle and become hittable")
        attach(app, "settings-voice-openrouter")

        // Restore On-device so simulator UserDefaults stay clean for later tests.
        onDevice.tap()
    }

    /// Settings › Preferences › Voice DJI Mic section: off by default, toggling on reveals the
    /// idle status and Scan action, tapping Scan discovers nearby transmitters, and selecting a
    /// device connects and reveals Forget device. Captures receipts on both phone (`iphone-app`)
    /// and wide (`ipad`).
    func testVoiceSettingsDJIMicToggleOffAndOnShowsDevicePicker() {
        let app = XCUIApplication.launched(
            mock: "settings",
            environment: ["HERDR_MOCK_DJI_MIC": "devices"]
        )
        let voiceRow = app.buttons["settings-voice"].firstMatch
        XCTAssertTrue(voiceRow.exists(within: 10), "Settings › Preferences should include the Voice row")
        var scrolls = 0
        while !app.frame.contains(voiceRow.frame), scrolls < 8 {
            app.swipeUp()
            scrolls += 1
        }
        voiceRow.tap()

        let djiToggle = app.descendants(matching: .any)["voice-dji-mic-toggle"].firstMatch
        XCTAssertTrue(djiToggle.exists(within: 10), "Voice page should offer the DJI Mic opt-in toggle")
        var toggleScrolls = 0
        while !app.frame.contains(djiToggle.frame), toggleScrolls < 6 {
            app.swipeUp()
            toggleScrolls += 1
        }
        XCTAssertEqual(djiToggle.value as? String, "0", "DJI Mic trigger must start off")
        djiToggle.waitForSettledFrame()
        attach(app, "settings-voice-dji-off")

        // Follow the real user flow: enable -> verify pre-scan state -> tap Scan for DJI Mic -> pick a discovered transmitter.
        djiToggle.tap()
        let statusRow = app.descendants(matching: .any)["voice-dji-mic-status"].firstMatch
        XCTAssertTrue(statusRow.exists(within: 5), "Enabling DJI Mic should reveal the DJI Mic status row")
        let preScanNotConnected = poll(5, every: 0.1) { statusRow.exists && statusRow.label.contains("Not connected") }
        XCTAssertTrue(
            preScanNotConnected,
            "Enabling DJI Mic without scanning must show Not connected (got: \(statusRow.label))"
        )
        let scanButton = app.buttons["voice-dji-mic-scan"].firstMatch
        XCTAssertTrue(scanButton.exists(within: 5), "Enabling DJI Mic should reveal the Scan for DJI Mic action")
        XCTAssertEqual(
            scanButton.label,
            "Scan for DJI Mic",
            "Before tapping Scan, the action button must read Scan for DJI Mic"
        )
        let firstDevice = app.buttons["voice-dji-mic-device-11111111-2222-3333-4444-555555555551"].firstMatch
        XCTAssertFalse(
            firstDevice.exists,
            "Discovered DJI Mic devices must not appear before tapping Scan for DJI Mic"
        )

        var scanScrolls = 0
        while !app.frame.contains(scanButton.frame), scanScrolls < 4 {
            app.swipeUp()
            scanScrolls += 1
        }
        XCTAssertTrue(scanButton.waitForHittable(timeout: 5), "Scan for DJI Mic button should become hittable")
        scanButton.tap()

        let secondDevice = app.buttons["voice-dji-mic-device-11111111-2222-3333-4444-555555555552"].firstMatch
        XCTAssertTrue(firstDevice.exists(within: 5), "Tapping Scan for DJI Mic should reveal the first discovered device")
        XCTAssertTrue(secondDevice.exists(within: 5), "Tapping Scan for DJI Mic should reveal the second discovered device")
        var pickerScrolls = 0
        while (!app.frame.contains(firstDevice.frame) || !app.frame.contains(secondDevice.frame)), pickerScrolls < 4 {
            app.swipeUp()
            pickerScrolls += 1
        }
        secondDevice.waitForSettledFrame()
        attach(app, "settings-voice-dji-on")

        firstDevice.tap()
        XCTAssertTrue(statusRow.exists(within: 5), "DJI Mic status row should remain visible after selecting a device")
        let connected = poll(5, every: 0.1) { statusRow.exists && statusRow.label.contains("Connected") }
        XCTAssertTrue(connected, "Selecting a device should transition voice-dji-mic-status to Connected (got: \(statusRow.label))")
        let forgetButton = app.buttons["voice-dji-mic-forget"].firstMatch
        XCTAssertTrue(forgetButton.exists(within: 5), "Selecting a device should reveal Forget device")
        XCTAssertTrue(forgetButton.waitForHittable(timeout: 5), "Forget device button should settle and become hittable")
        statusRow.waitForSettledFrame()
        attach(app, "settings-voice-dji-connected")

        // Restore off & forget so simulator UserDefaults stay clean for later tests.
        forgetButton.tap()
        // The scan list and the keyboard section can push the toggle more than one swipe up.
        var cleanupScrolls = 0
        while !djiToggle.isHittableOnScreen, cleanupScrolls < 4 {
            app.swipeDown()
            cleanupScrolls += 1
        }
        XCTAssertTrue(djiToggle.waitForHittable(timeout: 5), "DJI Mic toggle should be hittable for cleanup")
        djiToggle.tap()
        XCTAssertEqual(djiToggle.value as? String, "0", "DJI Mic toggle should restore to off")
    }

    // MARK: - Voice commands

    /// Settings › Voice inside the home (`list` mock, so the connected machine's roster is
    /// in): with the DJI Mic on, "Keep listening in background" shows and starts off, and
    /// VOICE COMMANDS lists the machine's agents. jarvis takes the alias "travis", which shows
    /// as a removable capsule and on the agent's row, then is removed again. Ends with the DJI
    /// Mic off and no alias, the simulator defaults.
    func testVoiceCommandsListTheMachinesAgentsAndEditTheirAliases() {
        let app = XCUIApplication.launched(mock: "list", environment: ["HERDR_MOCK_DJI_MIC": "devices"])
        let settingsTab = app.tabBars.buttons["Settings"].exists
            ? app.tabBars.buttons["Settings"] : app.buttons["Settings"].firstMatch
        XCTAssertTrue(settingsTab.exists(within: 15), "the home should offer Settings")
        settingsTab.tap()
        let voiceRow = app.buttons["settings-voice"].firstMatch
        XCTAssertTrue(voiceRow.exists(within: 10), "Settings › Preferences should include the Voice row")
        scrollIntoView(voiceRow, app)
        voiceRow.tap()

        let djiToggle = app.descendants(matching: .any)["voice-dji-mic-toggle"].firstMatch
        XCTAssertTrue(djiToggle.exists(within: 10), "Voice page should offer the DJI Mic opt-in toggle")
        scrollIntoView(djiToggle, app)
        XCTAssertEqual(djiToggle.value as? String, "0", "DJI Mic trigger must start off")
        XCTAssertTrue(djiToggle.waitForHittable(timeout: 5))
        djiToggle.tap()

        let background = app.descendants(matching: .any)["voice-dji-mic-background-toggle"].firstMatch
        XCTAssertTrue(background.exists(within: 5), "Enabling DJI Mic should reveal Keep listening in background")
        XCTAssertTrue(app.staticTexts["Keep listening in background"].firstMatch.exists)
        XCTAssertEqual(background.value as? String, "0", "Keep listening in background must be off by default")
        scrollIntoView(background, app)
        background.waitForSettledFrame()
        attach(app, "voice-commands-background-row")

        let header = app.staticTexts["VOICE COMMANDS"].firstMatch
        let jarvis = app.buttons["voice-alias-agent-jarvis"].firstMatch
        XCTAssertTrue(jarvis.exists(within: 10), "VOICE COMMANDS should list the machine's agent jarvis")
        scrollIntoView(jarvis, app)
        XCTAssertTrue(header.exists, "Voice page should have the VOICE COMMANDS group")
        XCTAssertLessThan(header.frame.minY, jarvis.frame.minY, "the agents sit under the VOICE COMMANDS header")
        XCTAssertTrue(app.buttons["voice-alias-agent-vetrina"].firstMatch.exists,
                      "VOICE COMMANDS should list every agent of the machine, vetrina too")
        XCTAssertFalse(app.staticTexts["Connect to a machine to add aliases for its agents."].exists,
                       "a connected machine's agents replace the not-connected line")
        jarvis.waitForSettledFrame()
        attach(app, "voice-commands-settings")

        jarvis.tap()
        let field = app.textFields["voice-alias-field"].firstMatch
        XCTAssertTrue(field.exists(within: 5), "opening jarvis should offer the alias field")
        let capsule = app.buttons["voice-alias-remove-travis"].firstMatch
        // A run that failed before its cleanup left the alias behind: start from none.
        if capsule.exists {
            capsule.tap()
            XCTAssertTrue(capsule.gone(within: 5))
        }
        scrollIntoView(field, app)
        field.tap()
        field.typeText("travis\n")
        XCTAssertTrue(capsule.exists(within: 5), "the added alias should show as a capsule")
        XCTAssertEqual(capsule.label, "Remove alias travis")
        XCTAssertTrue(poll(5, every: 0.1) { jarvis.label.contains("travis") },
                      "jarvis's row should show its alias (got \(jarvis.label))")
        XCTAssertNotEqual(field.value as? String, "travis", "adding an alias clears the field")
        scrollIntoView(capsule, app)
        capsule.waitForSettledFrame()
        attach(app, "voice-commands-aliases")

        capsule.tap()
        XCTAssertTrue(capsule.gone(within: 5), "tapping the capsule removes the alias")
        XCTAssertTrue(poll(5, every: 0.1) { jarvis.label.contains("Add alias") },
                      "without aliases jarvis's row offers Add alias (got \(jarvis.label))")

        // Restore DJI Mic off so simulator UserDefaults stay clean for later tests.
        scrollIntoView(djiToggle, app, up: false)
        // In the frame can still mean under the top bar: scroll on until it can be tapped.
        var cleanupScrolls = 0
        while !djiToggle.isHittableOnScreen, cleanupScrolls < 3 {
            app.swipeDown()
            cleanupScrolls += 1
        }
        XCTAssertTrue(djiToggle.waitForHittable(timeout: 5), "DJI Mic toggle should be hittable for cleanup")
        djiToggle.tap()
        XCTAssertEqual(djiToggle.value as? String, "0", "DJI Mic toggle should restore to off")
    }

    /// "open herdr app" heard on the Agents home (`chatview` mock, where herdr-app is an omp
    /// agent with a transcript) opens herdr-app's page in Chat. Only omp agents have Chat, and
    /// every `jarvis` in the mocks is a Claude agent.
    func testVoiceCommandOpenFromTheHomeOpensTheAgentInChat() {
        let app = launchVoiceCommand(mock: "chatview", transcript: "open herdr app",
                                     ["HERDR_MOCK_STILL": "1", "HERDR_STEADY_CARET": "1"])
        let chat = app.otherElements["chat-view"].firstMatch
        XCTAssertTrue(chat.exists(within: 15), "\"open herdr app\" should open herdr-app's page in Chat")
        XCTAssertTrue(app.buttons["chat-switch-chat"].isSelected, "Chat should be the selected segment")
        XCTAssertFalse(app.staticTexts["voice-command-notice"].exists, "an opened agent needs no notice")
    }

    /// A name two agents fit (`folders` mock: "herdr iop" is close to herdr-app and herdr-ios)
    /// never acts: the picker asks which agent, offering both, and Cancel closes it.
    func testVoiceCommandAmbiguousNameShowsThePicker() {
        let app = launchVoiceCommand(mock: "folders", transcript: "open herdr iop")
        let title = app.staticTexts["voice-command-picker-title"].firstMatch
        XCTAssertTrue(title.exists(within: 15), "an ambiguous name should show the picker")
        XCTAssertEqual(title.label, "Which agent is \u{201C}herdr iop\u{201D}?")
        let herdrApp = app.buttons["voice-command-choice-herdr-app"].firstMatch
        let herdrIOS = app.buttons["voice-command-choice-herdr-ios"].firstMatch
        XCTAssertTrue(herdrApp.exists, "the picker should offer herdr-app")
        XCTAssertTrue(herdrIOS.exists, "the picker should offer herdr-ios")
        XCTAssertLessThan(herdrApp.frame.minY, herdrIOS.frame.minY, "the closer match leads")
        let cancel = app.buttons["voice-command-picker-cancel"].firstMatch
        XCTAssertTrue(cancel.exists)
        cancel.waitForSettledFrame()
        attach(app, "voice-command-picker")

        cancel.tap()
        XCTAssertTrue(title.gone(within: 5), "Cancel should close the picker")
    }

    /// While a command capture listens, the notice at the top shows what it hears with Cancel;
    /// Cancel drops it without resolving (`HERDR_MOCK_VOICE_HOLD` keeps it listening).
    func testVoiceCommandListeningShowsWhatItHearsAndCancels() {
        let app = launchVoiceCommand(mock: "list", transcript: "tell jarvis to run the tests",
                                     ["HERDR_MOCK_VOICE_HOLD": "1"])
        let listening = app.staticTexts["voice-command-listening"].firstMatch
        XCTAssertTrue(listening.exists(within: 15), "a command capture should show the listening notice")
        XCTAssertEqual(listening.label, "tell jarvis to run the tests")
        let cancel = app.buttons["voice-command-cancel"].firstMatch
        XCTAssertTrue(cancel.exists, "the listening notice should offer Cancel")
        listening.waitForSettledFrame()
        attach(app, "voice-command-listening")

        cancel.tap()
        XCTAssertTrue(listening.gone(within: 5), "Cancel should end the capture")
        XCTAssertFalse(app.staticTexts["voice-command-notice"].exists(within: 2),
                       "a cancelled capture resolves nothing")
        XCTAssertFalse(app.otherElements["chat-view"].exists, "a cancelled tell opens no agent")
    }

    /// A capture started without the DJI Mic (Shortcut, Control Center) has no button to press
    /// again: Done on the listening notice ends it and acts on what it heard.
    func testVoiceCommandDoneFinishesAHeldCapture() {
        let app = launchVoiceCommand(mock: "chatview", transcript: "open herdr app",
                                     ["HERDR_MOCK_VOICE_HOLD": "1", "HERDR_MOCK_STILL": "1",
                                      "HERDR_STEADY_CARET": "1"])
        let listening = app.staticTexts["voice-command-listening"].firstMatch
        XCTAssertTrue(listening.exists(within: 15), "a command capture should show the listening notice")
        let done = app.buttons["voice-command-done"].firstMatch
        XCTAssertTrue(done.exists, "the listening notice should offer Done")
        XCTAssertTrue(app.buttons["voice-command-cancel"].exists, "Cancel stays with Done")

        done.tap()
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 15),
                      "Done should act on \"open herdr app\" and open herdr-app's page in Chat")
        XCTAssertTrue(listening.gone(within: 5), "Done should end the capture")
    }

    /// The island while it hears words: it hangs from the top of the screen with the words, the
    /// close button in its header and the send button beside the waveform, over an agent's Chat
    /// ("A · Island" with "C · One send button").
    func testVoiceIslandHearingScreenshot() {
        let app = launchVoiceCommand(mock: "chatview", transcript: "tell herdr app to rerun the failing tests",
                                     ["HERDR_MOCK_VOICE_HOLD": "1", "HERDR_MOCK_STILL": "1",
                                      "HERDR_STEADY_CARET": "1"])
        let listening = app.staticTexts["voice-command-listening"].firstMatch
        XCTAssertTrue(listening.exists(within: 15), "a command capture should show the island")
        XCTAssertEqual(listening.label, "tell herdr app to rerun the failing tests")
        let done = app.buttons["voice-command-done"].firstMatch
        let cancel = app.buttons["voice-command-cancel"].firstMatch
        XCTAssertTrue(done.exists, "the island should offer Done")
        XCTAssertTrue(cancel.exists, "the island should offer Cancel")
        XCTAssertLessThan(cancel.frame.maxY, done.frame.minY, "Cancel sits in the header, above Done")
        XCTAssertLessThan(done.frame.maxY, app.frame.height / 3, "the island hangs from the top of the screen")
        done.waitForSettledFrame()
        attach(app, "voice-island-hearing")
    }

    /// The picker inside the island: the close button in the header, the question, one row per agent.
    func testVoiceIslandPickerScreenshot() {
        let app = launchVoiceCommand(mock: "folders", transcript: "open herdr iop")
        let title = app.staticTexts["voice-command-picker-title"].firstMatch
        XCTAssertTrue(title.exists(within: 15), "an ambiguous name should show the picker")
        let herdrApp = app.buttons["voice-command-choice-herdr-app"].firstMatch
        let cancel = app.buttons["voice-command-picker-cancel"].firstMatch
        XCTAssertTrue(herdrApp.exists, "the picker should offer herdr-app")
        XCTAssertLessThan(title.frame.maxY, herdrApp.frame.minY, "the rows follow the question")
        XCTAssertLessThan(cancel.frame.maxY, title.frame.minY, "Cancel sits in the header, above the question")
        cancel.waitForSettledFrame()
        attach(app, "voice-island-picker")
    }

    // MARK: - Voice keyboard shortcut

    /// Settings › Voice › Keyboard shortcut starts at ⇧⌘Space. Tapping it records: Shift+V is
    /// typing and is refused with the reason, ⌥⌘V is saved and shown on the row. Turn off shows
    /// Off; recording ⇧⌘Space again restores the default, the simulator's starting state.
    func testVoiceKeyboardShortcutRecordsANewCombination() {
        let app = XCUIApplication.launched(mock: "settings")
        let voiceRow = app.buttons["settings-voice"].firstMatch
        XCTAssertTrue(voiceRow.exists(within: 10), "Settings › Preferences should include the Voice row")
        scrollIntoView(voiceRow, app)
        voiceRow.tap()

        let row = app.buttons["voice-keyboard-shortcut"].firstMatch
        XCTAssertTrue(row.exists(within: 10), "Voice page should offer the keyboard shortcut row")
        scrollIntoView(row, app)
        XCTAssertEqual(row.value as? String, "⇧⌘Space", "the shortcut starts at ⇧⌘Space")

        row.tap()
        XCTAssertTrue(poll(5, every: 0.1) { row.value as? String == "Press keys…" },
                      "tapping the row should record (got \(String(describing: row.value)))")
        let hint = app.staticTexts["voice-keyboard-shortcut-hint"].firstMatch
        XCTAssertTrue(hint.exists(within: 5), "recording should say what to press")
        app.typeKey("v", modifierFlags: .shift)
        XCTAssertTrue(poll(5, every: 0.1) { hint.label.hasPrefix("Include") },
                      "a combination without ⌘, ⌥ or ⌃ should be refused (got \(hint.label))")
        XCTAssertEqual(row.value as? String, "Press keys…", "a refused combination keeps recording")

        app.typeKey("v", modifierFlags: [.command, .option])
        XCTAssertTrue(poll(5, every: 0.1) { row.value as? String == "⌥⌘V" },
                      "the recorded combination should show on the row (got \(String(describing: row.value)))")
        XCTAssertTrue(hint.gone(within: 5), "a saved combination ends recording")
        row.waitForSettledFrame()
        attach(app, "voice-keyboard-shortcut-setting")

        row.tap()
        let off = app.buttons["voice-keyboard-shortcut-off"].firstMatch
        XCTAssertTrue(off.exists(within: 5), "recording should offer Turn off")
        off.tap()
        XCTAssertTrue(poll(5, every: 0.1) { row.value as? String == "Off" }, "Turn off should show Off")

        // Restore the default so simulator UserDefaults stay clean for later tests.
        row.tap()
        XCTAssertTrue(hint.exists(within: 5))
        app.typeKey(XCUIKeyboardKey.space.rawValue, modifierFlags: [.command, .shift])
        XCTAssertTrue(poll(5, every: 0.1) { row.value as? String == "⇧⌘Space" },
                      "recording ⇧⌘Space should restore the default")
    }

    /// On the Agents home, ⇧⌘Space opens the island (`HERDR_MOCK_VOICE_MANUAL`: nothing starts
    /// by itself). Pressed again it finishes the capture like Done: "good morning" is no command,
    /// so the island says so.
    func testVoiceKeyboardShortcutOpensTheIslandAndFinishesLikeDone() {
        let app = launchVoiceCommand(mock: "list", transcript: "good morning",
                                     ["HERDR_MOCK_VOICE_HOLD": "1", "HERDR_MOCK_VOICE_MANUAL": "1"])
        let listening = app.staticTexts["voice-command-listening"].firstMatch
        XCTAssertTrue(app.staticTexts["jarvis"].firstMatch.exists(within: 15), "the home should list its agents")
        XCTAssertFalse(listening.exists(within: 2), "no capture starts without the shortcut")

        pressVoiceShortcut(app)
        XCTAssertTrue(listening.exists(within: 10), "⇧⌘Space should open the island")
        listening.waitForSettledFrame()
        attach(app, "voice-keyboard-island")

        pressVoiceShortcut(app)
        let notice = app.staticTexts["voice-command-notice"].firstMatch
        XCTAssertTrue(notice.exists(within: 10), "pressing the shortcut again should finish the capture")
        XCTAssertEqual(notice.label, "Didn't catch a command")
        XCTAssertTrue(listening.gone(within: 5), "the finished capture stops listening")
    }

    /// A command capture that runs into the two-minute limit (`HERDR_DICTATION_LIMIT`) acts on
    /// what it heard and says that recording stopped.
    func testVoiceCommandStoppedAtTheLimitActsAndSaysSo() {
        let app = XCUIApplication.launched(
            mock: "chatview",
            environment: ["HERDR_MOCK_STILL": "1", "HERDR_STEADY_CARET": "1",
                          "HERDR_DICTATION_LIMIT": "open herdr app"]
        )
        XCTAssertTrue(app.staticTexts["herdr-app"].firstMatch.exists(within: 15), "the home should list its agents")
        pressVoiceShortcut(app)
        let notice = app.staticTexts["voice-command-notice"].firstMatch
        XCTAssertTrue(notice.exists(within: 5), "the island should say that recording stopped")
        XCTAssertEqual(notice.label, "Recording stopped at the limit of 2 minutes.")
        attach(app, "voice-command-two-minute-limit")
        XCTAssertTrue(app.otherElements["chat-view"].firstMatch.exists(within: 15), "the command should still run")
        XCTAssertTrue(notice.gone(within: 5))
    }

    func testCappedVoiceCommandWarnsBeforeAgentChoice() {
        let app = XCUIApplication.launched(mock: "folders", environment: ["HERDR_DICTATION_LIMIT": "open herdr iop"])
        XCTAssertTrue(app.descendants(matching: .any)["agent-folder-herdr"].exists(within: 15),
                      "the two agents in the closed Herdr folder should be available")
        pressVoiceShortcut(app)
        let note = app.staticTexts["voice-command-picker-note"].firstMatch
        XCTAssertTrue(note.exists(within: 5))
        XCTAssertEqual(note.label, "Recording stopped at the limit of 2 minutes.")
        XCTAssertTrue(app.buttons["voice-command-choice-herdr-app"].firstMatch.exists)
        attach(app, "voice-command-capped-picker")
        app.buttons["voice-command-picker-cancel"].firstMatch.tap()
        XCTAssertTrue(note.gone(within: 5))
        XCTAssertFalse(app.otherElements["chat-view"].firstMatch.exists)
    }

    private func pressVoiceShortcut(_ app: XCUIApplication) {
        app.typeKey(XCUIKeyboardKey.space.rawValue, modifierFlags: [.command, .shift])
    }

    /// `mock` with `HERDR_MOCK_VOICE_TRANSCRIPT`: once the home has its agents, a capture hears
    /// `transcript` without the microphone (App/VoiceCommandCenter.swift).
    private func launchVoiceCommand(mock: String, transcript: String,
                                    _ environment: [String: String] = [:]) -> XCUIApplication {
        XCUIApplication.launched(
            mock: mock,
            environment: environment.merging(["HERDR_MOCK_VOICE_TRANSCRIPT": transcript]) { _, new in new }
        )
    }

    /// Swipes (up by default) until `element` is inside the app's frame, at most `maxSwipes` times.
    private func scrollIntoView(_ element: XCUIElement, _ app: XCUIApplication, up: Bool = true, maxSwipes: Int = 8) {
        var swipes = 0
        while !(element.exists && app.frame.contains(element.frame)), swipes < maxSwipes {
            if up { app.swipeUp() } else { app.swipeDown() }
            swipes += 1
        }
    }
}
