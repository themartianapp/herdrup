import UIKit
import XCTest

/// Status shapes that nobody can see must not move: a repeating SwiftUI animation drives the
/// display link every frame even behind another view (#427: an idle Mac app at 66% CPU).
/// Ones that can be seen must move, on screen, not just be counted (build 203).
final class StatusMotionTests: XCTestCase {
    override func setUp() { super.setUp(); continueAfterFailure = false }

    /// The DEBUG `status-motion` probe: how many `TurningRing`s and `ActivitySpinner`s are moving
    /// (its label; polled every 250 ms, so read it after a pause).
    private func moving(_ app: XCUIApplication) -> Int {
        let probe = app.descendants(matching: .any)["status-motion"].firstMatch
        XCTAssertTrue(probe.exists(within: 5), "the DEBUG status-motion probe should be present")
        return Int(probe.label) ?? -1
    }

    private func launchList() -> XCUIApplication {
        let app = XCUIApplication.launched(mock: "list", environment: [
            // The open pane's blinking caret never lets XCUITest's idle wait finish (60 s a tap).
            "HERDR_STEADY_CARET": "1",
            // These tests photograph the shapes moving.
            "HERDR_NO_ANIMATIONS": "0",
        ])
        XCTAssertTrue(app.staticTexts["herdr-app"].firstMatch.exists(within: 15),
                      "the roster should list the working agent")
        return app
    }

    /// Whether `shape` visibly moves on screen. Its frame is read once, after a 0.25 s settle
    /// (so a tab switch's own fade is over); the first photo follows, then four more 0.25 s
    /// apart; it moves when at least two of them differ from the first. A ring that turns once
    /// per 0.9 s, or a spinner that steps a spoke every 0.1 s, never comes back to the same pixels; a
    /// stuck one stays put, and a single late redraw cannot pass for motion. Counting the
    /// motion in the view tree (`moving`) cannot see a motion that never starts.
    ///
    /// The photos are of the SCREEN, all cut to that one frame, not `shape.screenshot()`,
    /// which looks the shape up again for every photo. Each lookup runs XCTest's automation
    /// inside the app, which writes stderr lines for every accessibility attribute it fetches,
    /// and xcodebuild drains that pty on its own main thread. The eleven lookups of one check
    /// of the ring, the roster's last element, wrote ~40,000 lines in 5 s; once xcodebuild
    /// fell behind, the app's main thread sat in that write inside XCTest's query past its
    /// 30 s deadline, three times over: "Failed to get matching snapshots: Timed out while
    /// evaluating UI query" (runs 41812896614 and 42376372751: both spindumps hold the main
    /// thread in `writev` → `spec_write` under `-[XCTElementQuery _firstMatchingSnapshot…]`).
    /// One cut still sees both motions: the ring's frame stays 24.5 pt while it turns, and the
    /// spinner's stays 11 pt while its spokes step round inside it. A stuck shape's pixels stay
    /// identical.
    private func moves(_ shape: XCUIElement) -> Bool {
        XCTAssertTrue(shape.exists(within: 10), "the status shape should be on screen")
        usleep(250_000)   // Kept: photos over time are the measurement of motion.
        return changedPhotos(of: shape.frame, named: shape.identifier, expectingMotion: true) >= 2
    }

    /// How many of four photos of `frame`, 0.25 s apart, differ from a first one taken at once
    /// (see `moves`); -1 (after failing the test) when `frame` is not on the screen. A shape
    /// that holds still changes none. The first photo is attached when the count goes against
    /// `expectingMotion` (fewer than two changed, or any did).
    private func changedPhotos(of frame: CGRect, named name: String, expectingMotion: Bool) -> Int {
        let first = XCUIScreen.main.screenshot()
        guard let firstPixels = pixels(of: frame, in: first) else {
            XCTFail("the status shape's frame \(frame) is not on the screen")
            return -1
        }
        var changed = 0
        for _ in 0..<4 {
            usleep(250_000)   // Kept: the interval between photos.
            guard let photo = pixels(of: frame, in: XCUIScreen.main.screenshot()) else {
                XCTFail("the status shape's frame \(frame) is not on the screen")
                return -1
            }
            if photo != firstPixels { changed += 1 }
        }
        // Keep the whole first photo in the result bundle: it also shows what was in front.
        if expectingMotion ? changed < 2 : changed > 0 {
            attach(first, "\(name) at \(frame): \(changed)/4 photos changed")
        }
        return changed
    }

    /// The `StatusDot` of a chat card row (`ChatReviewRow`, `ChatCiCheckRow`, `ChatCiJobRowView`):
    /// the dot is hidden from accessibility inside the row's one element, and sits alone in the
    /// row's leading column, 12 pt wide (`Space.stackLarge`) before an 8 pt gap, the row's
    /// full height. That column, and nothing else of the row (its ticking elapsed time), is
    /// photographed. The row's frame is read once it has settled (a sheet slides in).
    private func dotColumn(of row: XCUIElement) -> CGRect {
        XCTAssertTrue(row.waitForHittable(timeout: 10), "the row should be on screen: \(row)")
        row.waitForSettledFrame()
        let frame = row.frame
        return CGRect(x: frame.minX, y: frame.minY, width: 12, height: frame.height)
    }

    /// Scrolls the status board, which takes at most half the chat, until `row` is wholly in it.
    private func reveal(_ row: XCUIElement, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let board = app.descendants(matching: .any)["chat-status-board"].firstMatch
        XCTAssertTrue(board.exists(within: 5), "the status board should be open", file: file, line: line)
        for _ in 0..<6 where !board.frame.contains(row.frame) {
            if row.frame.midY > board.frame.midY { board.swipeUp(velocity: .slow) } else { board.swipeDown(velocity: .slow) }
            row.waitForSettledFrame()
        }
        XCTAssertTrue(board.frame.contains(row.frame), "\(row.frame) should be inside the board \(board.frame)", file: file, line: line)
    }

    /// A chat card row by its identifier and the start of its accessibility label.
    private func chatRow(_ app: XCUIApplication, _ identifier: String, _ label: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@", identifier, label))
            .firstMatch
    }

    /// The pixels of `frame` (points) in `shot`, PNG-encoded; nil when none of it is there.
    private func pixels(of frame: CGRect, in shot: XCUIScreenshot) -> Data? {
        guard let image = shot.image.cgImage, shot.image.size.width > 0 else { return nil }
        let scale = CGFloat(image.width) / shot.image.size.width
        let rect = CGRect(x: frame.minX * scale, y: frame.minY * scale,
                          width: frame.width * scale, height: frame.height * scale).integral
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return nil }
        return UIImage(cgImage: crop).pngData()
    }

    /// A status shape by its identifier alone. A string subscript also compares label, value
    /// and placeholder value, so every element before the shape had four attributes fetched
    /// (and logged, see `moves`) instead of one.
    private func shape(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", identifier))
            .firstMatch
    }

    private func ring(_ app: XCUIApplication) -> XCUIElement {
        shape(app, "status-ring")
    }

    /// The working pane header's activity spinner (owner picks 2026-11-24, item 6).
    private func spinner(_ app: XCUIApplication) -> XCUIElement {
        shape(app, "status-spinner")
    }

    /// iPhone: whether the row just tapped brought its pane to the front. Existence cannot
    /// tell: a kept-alive pane's terminal surface and spinner stay in the accessibility tree behind
    /// the roster. The tab bar can: it is in the tree exactly while no pane is fronted (every
    /// full tree of run 42376372751). In run 40472854194 the re-tapped row left the roster on
    /// screen, `terminalSurface` was found anyway, `moving` counted the roster's ring as the
    /// pane's dot, and the dot photographed was the hidden pane's: background only.
    private func paneInFront(_ app: XCUIApplication) -> Bool {
        app.tabBars.firstMatch.gone(within: 10)
    }

    /// The owner's report (build 203): Agents → Gram → Agents left the working ring stuck.
    /// One launch for the three moments the ring must turn: first open, back from Gram, back
    /// from Settings (each tab switch builds a fresh motion that must start).
    func testRingTurnsOnOpenAndAfterTabSwitches() {
        let app = launchList()
        XCTAssertTrue(moves(ring(app)), "the working row's ring turns")
        app.buttons["Gram"].firstMatch.tap()
        sleep(1)   // Kept: a real stay on Gram, so the roster's shapes stop before they restart.
        app.buttons["Agents"].firstMatch.tap()
        XCTAssertTrue(moves(ring(app)), "back from Gram, the working row's ring turns again")
        app.buttons["Settings"].firstMatch.tap()
        sleep(1)   // Kept: as above, on Settings.
        app.buttons["Agents"].firstMatch.tap()
        XCTAssertTrue(moves(ring(app)), "back from Settings, the working row's ring turns again")
        app.terminate()
    }

    /// Chat's running review and CI dots pulse on screen (herdrup#1227, #1235): motion on, the
    /// `chatview` mock with its two gitmoot reviews (`HERDR_CHAT_UX_REVIEWS`) and two CI checks
    /// (`HERDR_CHAT_UX_CI_CHECKS`). The running review's dot and the running check's dot change
    /// opacity; so does the running job's in the check's sheet. Their finished neighbours, the
    /// approved review and the passed `clippy` job, hold still with motion on.
    /// `HERDR_MOCK_STILL` keeps the roster's ring and the chat's working dots out of the photos.
    func testChatReviewAndCiDotsPulseOnlyWhileRunning() {
        let app = XCUIApplication.launched(mock: "chatview", environment: [
            "HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1",
            "HERDR_CHAT_UX_REVIEWS": "1", "HERDR_CHAT_UX_CI_CHECKS": "1",
            // These tests photograph the shapes moving.
            "HERDR_NO_ANIMATIONS": "0",
        ])
        // As ChatUXSmokeTests: a still herdr-app may sit in a folded Idle group.
        let agent = app.staticTexts["herdr-app"].firstMatch
        if !agent.exists(within: 5) {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            if idle.exists(within: 5) { idle.tapToExpand() }
        }
        XCTAssertTrue(agent.exists(within: 15), "the home should list herdr-app")
        agent.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 12))

        let statusLine = app.buttons["chat-status-line"]
        XCTAssertTrue(statusLine.waitForHittable(timeout: 12), "the status line should appear: \(app.debugDescription)")
        statusLine.tap()

        let running = chatRow(app, "chat-gitmoot-review-row", "PR #697 · herdr,")
        XCTAssertTrue(running.exists(within: 12), "the running review should list: \(app.debugDescription)")
        reveal(running, in: app)
        XCTAssertGreaterThanOrEqual(changedPhotos(of: dotColumn(of: running), named: "running review dot",
                                                  expectingMotion: true), 2,
                                    "the running review's dot pulses on screen")
        let check = chatRow(app, "chat-ci-check-row", "PR #748")
        XCTAssertTrue(check.exists(within: 8), "the CI card should list the running check")
        reveal(check, in: app)
        XCTAssertGreaterThanOrEqual(changedPhotos(of: dotColumn(of: check), named: "running CI check dot",
                                                  expectingMotion: true), 2,
                                    "the running CI check's dot pulses on screen")

        let finished = app.buttons["chat-gitmoot-reviews-finished"]
        XCTAssertTrue(finished.exists(within: 8), "the finished review folds under its disclosure")
        reveal(finished, in: app)
        finished.tap()
        let approved = chatRow(app, "chat-gitmoot-review-row", "PR #1112 · herdrup,")
        XCTAssertTrue(approved.exists(within: 6), "the approved review should unfold")
        reveal(approved, in: app)
        XCTAssertEqual(changedPhotos(of: dotColumn(of: approved), named: "approved review dot",
                                     expectingMotion: false), 0,
                       "a finished review's dot holds still")

        reveal(check, in: app)
        check.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ci-check-sheet"].firstMatch.exists(within: 8),
                      "the running check's runs should open")
        let job = chatRow(app, "chat-ci-job-row", "cargo test (linux),")
        XCTAssertTrue(job.exists(within: 8), "the running job should list: \(app.debugDescription)")
        XCTAssertGreaterThanOrEqual(changedPhotos(of: dotColumn(of: job), named: "running CI job dot",
                                                  expectingMotion: true), 2,
                                    "the running CI job's dot pulses on screen")
        let passed = chatRow(app, "chat-ci-job-row", "clippy,")
        XCTAssertTrue(passed.exists(within: 4), "the passed job should list")
        XCTAssertEqual(changedPhotos(of: dotColumn(of: passed), named: "passed CI job dot",
                                     expectingMotion: false), 0,
                       "a finished CI job's dot holds still")
        app.terminate()
    }

    /// The working pane's header spinner, left for Gram and fronted again (iPhone: back to the
    /// roster and the row again; iPad: the pane stays beside the roster).
    func testPaneSpinnerTurnsAfterGram() {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let app = launchList()
        let row = app.staticTexts["herdr-app"].firstMatch
        row.tap()
        XCTAssertTrue(app.terminalSurface.exists(within: 10),
                      "the pane should open")
        XCTAssertTrue(moves(spinner(app)), "the working pane's spinner turns")

        if !pad { app.buttons["Back"].firstMatch.tap() }
        app.buttons["Gram"].firstMatch.tap()
        sleep(1)   // Kept: a real stay on Gram, so the pane's spinner stops before it restarts.
        app.buttons["Agents"].firstMatch.tap()
        if !pad {
            row.tap()
            XCTAssertTrue(paneInFront(app), "the kept-alive pane should come back to the front")
        }
        XCTAssertTrue(moves(spinner(app)), "back from Gram, the working pane's spinner turns again")
        app.terminate()
    }

    /// The list mock has one working agent, herdr-app: its roster ring turns, its open pane's
    /// spinner turns. Covered by the pane (iPhone) the ring stops; behind Gram and Settings the
    /// kept-alive pane's spinner stops too. Back on Agents, and back from the Home screen, the
    /// same shapes move again.
    func testHiddenStatusShapesHoldStill() {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let app = XCUIApplication.launched(mock: "list", environment: [
            // The open pane's blinking caret never lets XCUITest's idle wait finish (60 s a tap).
            // The status shapes' SwiftUI animations do not hold it up.
            "HERDR_STEADY_CARET": "1",
            // The shapes must move on screen (`moves`).
            "HERDR_NO_ANIMATIONS": "0",
        ])
        let row = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(row.exists(within: 15), "the roster should list the working agent")
        // Kept, here and before every count below: each count is read one second after the
        // screen changed, so a shape that starts moving again late is caught. A wait for the
        // expected count would pass on a count that is right only for a moment.
        sleep(1)
        XCTAssertEqual(moving(app), 1, "the working row's ring turns on the roster")

        row.tap()
        XCTAssertTrue(app.terminalSurface.exists(within: 10),
                      "the pane should open")
        sleep(1)
        // iPad / Mac keep the roster beside the pane: its ring and the pane's spinner. iPhone
        // covers the roster: the spinner alone.
        XCTAssertEqual(moving(app), pad ? 2 : 1, "only what is on screen moves with the pane open")

        if !pad { app.buttons["Back"].firstMatch.tap() }
        app.buttons["Gram"].firstMatch.tap()
        sleep(1)
        XCTAssertEqual(moving(app), 0, "nothing moves behind Gram: the kept-alive pane holds still")

        app.buttons["Settings"].firstMatch.tap()
        sleep(1)
        XCTAssertEqual(moving(app), 0, "nothing moves behind Settings")

        app.buttons["Agents"].firstMatch.tap()
        sleep(1)
        // iPad / Mac: the roster and the still-fronted pane come back together. iPhone: the roster.
        XCTAssertEqual(moving(app), pad ? 2 : 1, "back on Agents, what is on screen moves again")
        XCTAssertTrue(moves(ring(app)), "back on Agents, the ring turns on screen")
        if !pad {
            row.tap()
            XCTAssertTrue(paneInFront(app), "the kept-alive pane should come back to the front")
            sleep(1)
            XCTAssertEqual(moving(app), 1, "the kept-alive pane's spinner turns again in front")
            XCTAssertTrue(moves(spinner(app)), "the kept-alive pane's spinner turns on screen")
        }

        // Everything holds still while the scene is not active, and resumes together.
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        sleep(1)
        XCTAssertEqual(moving(app), pad ? 2 : 1, "back from the Home screen, the same shapes move again")
        XCTAssertTrue(moves(pad ? ring(app) : spinner(app)), "back from the Home screen, they move on screen")
        app.terminate()
    }
}
