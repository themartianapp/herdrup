import UIKit
import XCTest

final class ReplyListenTests: XCTestCase {
    private func launch(fixture: String, _ environment: [String: String] = [:]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.launched(mock: "chatview", environment: [
            "HERDR_STEADY_CARET": "1",
            "HERDR_MOCK_STILL": "1",
            "HERDR_CHAT_UX_SMOKE": "1",
            "HERDR_LISTEN_FIXTURE": fixture,
        ].merging(environment) { _, new in new })
        let agent = app.staticTexts["herdr-app"].firstMatch
        if !agent.exists {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            if idle.exists(within: 5) { idle.tapToExpand() }
        }
        XCTAssertTrue(agent.exists(within: 12), app.debugDescription)
        agent.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 12), app.debugDescription)
        return app
    }

    /// The button `id` that can be tapped now. A page keeps its own player behind a sheet, with
    /// the same identifiers, so the first match may be the covered one.
    private func reachable(_ app: XCUIApplication, _ id: String, within timeout: TimeInterval = 5) -> XCUIElement? {
        var found: XCUIElement?
        _ = poll(timeout, every: 0.2) {
            found = app.buttons.matching(identifier: id).allElementsBoundByIndex.last { $0.isHittableOnScreen }
            return found != nil
        }
        return found
    }

    /// The setup notice is on screen, and the device voice plays from it.
    private func noticeOffersTheDeviceVoice(_ app: XCUIApplication, _ place: String) {
        guard let useDeviceVoice = reachable(app, "listen-device-voice") else {
            return XCTFail("Listen without a key must show its notice in \(place): \(app.debugDescription)")
        }
        record(app, "Listen - needs setup in \(place)")
        useDeviceVoice.tap()
        XCTAssertNotNil(reachable(app, "listen-play-pause"), app.debugDescription)
        guard let stop = reachable(app, "listen-stop") else {
            return XCTFail("no × on the player in \(place): \(app.debugDescription)")
        }
        stop.tap()
        XCTAssertTrue(poll(4, every: 0.1) {
            !app.buttons["listen-device-voice"].firstMatch.exists
                && reachable(app, "listen-stop", within: 0) == nil
        }, "× closes the player in \(place)")
    }

    /// A topic's chat has its own composer: it must turn into the same notice and player.
    func testListenWithoutKeyShowsItsNoticeInATopic() {
        continueAfterFailure = false
        let app = XCUIApplication.launched(mock: "chatview", environment: [
            "HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1",
            "HERDR_MOCK_TOPICS": "1", "HERDR_LISTEN_FIXTURE": "no-key",
        ])
        let agent = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(agent.exists(within: 12), app.debugDescription)
        agent.tap()
        let topics = app.buttons["chat-switch-topics"]
        XCTAssertTrue(topics.exists(within: 12), app.debugDescription)
        topics.tap()
        let topic = app.buttons["topic-row-t-board"].firstMatch
        XCTAssertTrue(topic.exists(within: 8), app.debugDescription)
        topic.tap()
        XCTAssertTrue(app.staticTexts["topic-chat-title"].firstMatch.exists(within: 10), app.debugDescription)
        visibleListenButton(app).tap()
        noticeOffersTheDeviceVoice(app, "a topic")
    }

    /// Backgrounding while paused in a topic keeps Listen paused on return; leaving the topic
    /// stops it (#1391, #1404).
    func testTopicListenSurvivesBackgroundAndStopsWhenLeavingTopic() {
        continueAfterFailure = false
        let app = XCUIApplication.launched(mock: "chatview", environment: [
            "HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1",
            "HERDR_MOCK_TOPICS": "1", "HERDR_LISTEN_FIXTURE": "1",
        ])
        let agent = app.staticTexts["herdr-app"].firstMatch
        XCTAssertTrue(agent.exists(within: 12), app.debugDescription)
        agent.tap()
        let topics = app.buttons["chat-switch-topics"]
        XCTAssertTrue(topics.exists(within: 12), app.debugDescription)
        topics.tap()
        let topic = app.buttons["topic-row-t-board"].firstMatch
        XCTAssertTrue(topic.exists(within: 8), app.debugDescription)
        topic.tap()
        XCTAssertTrue(app.staticTexts["topic-chat-title"].firstMatch.exists(within: 10), app.debugDescription)

        // The topic page slides in: a tap on the moving button misses it.
        let listen = visibleListenButton(app)
        var frame = CGRect.null
        XCTAssertTrue(poll(8, every: 0.3) {
            defer { frame = listen.frame }
            return listen.frame == frame
        }, "the Listen button never came to rest")
        listen.tap()
        let player = app.descendants(matching: .any)["listen-player"].firstMatch
        XCTAssertTrue(player.exists(within: 5), app.debugDescription)
        let status = app.staticTexts["listen-status"].firstMatch
        // "Preparing" has the player and its status, but no play button yet.
        guard let playPause = reachable(app, "listen-play-pause") else {
            return XCTFail("Expected play/pause button in topic player: \(app.debugDescription)")
        }
        XCTAssertTrue(poll(4, every: 0.1) { status.exists && status.label.contains("Playing") },
                      "Expected Playing status, got \(status.label)")
        playPause.tap()
        XCTAssertTrue(poll(4, every: 0.1) { status.exists && status.label.contains("Paused") },
                      "Expected Paused status, got \(status.label)")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))

        XCTAssertTrue(app.staticTexts["topic-chat-title"].firstMatch.exists(within: 10), app.debugDescription)
        XCTAssertTrue(player.exists(within: 5), "Paused player must survive backgrounding in a topic")
        XCTAssertTrue(poll(4, every: 0.1) { status.exists && status.label.contains("Paused") },
                      "Expected Paused status after returning from background, got \(status.label)")

        // Leaving the topic stops Listen.
        let back = app.buttons["topic-back"].firstMatch
        let inboxRow = app.buttons["topics-inbox-row"].firstMatch
        // A tap in the first moment after the app comes back can be lost: tap again.
        for _ in 0..<3 where !inboxRow.exists {
            if back.exists(within: 3) { back.tap() }
            _ = inboxRow.exists(within: 3)
        }
        XCTAssertTrue(inboxRow.exists, app.debugDescription)
        inboxRow.tap()
        XCTAssertTrue(poll(4, every: 0.1) { !player.exists },
                      "Leaving the topic must stop the paused Listen player")
    }

    /// A subagent's conversation opens in a sheet over the page and its composer.
    func testListenWithoutKeyShowsItsNoticeInAReadOnlySheet() {
        let app = launch(fixture: "no-key", ["HERDR_CHAT_UX_SUBAGENTS": "1"])
        let statusLine = app.buttons["chat-status-line"]
        XCTAssertTrue(statusLine.waitForHittable(timeout: 12), app.debugDescription)
        statusLine.tap()
        let row = app.descendants(matching: .any).matching(identifier: "chat-subagent-row").element(boundBy: 1)
        XCTAssertTrue(row.exists(within: 12), app.debugDescription)
        row.tap()
        XCTAssertTrue(app.buttons["chat-subagent-done"].exists(within: 10), app.debugDescription)
        visibleListenButton(app).tap()
        noticeOffersTheDeviceVoice(app, "a read-only sheet")
    }

    /// The Listen button of the newest reply on screen. Every turn's final reply has
    /// one; earlier turns' buttons sit above the viewport, so `firstMatch` is not tappable.
    private func visibleListenButton(_ app: XCUIApplication) -> XCUIElement {
        let buttons = app.buttons.matching(identifier: "chat-listen")
        XCTAssertTrue(buttons.firstMatch.exists(within: 8), app.debugDescription)
        var visible: XCUIElement?
        XCTAssertTrue(poll(8, every: 0.2) {
            visible = buttons.allElementsBoundByIndex.last { $0.isHittableOnScreen }
            return visible != nil
        }, app.debugDescription)
        return visible ?? buttons.firstMatch
    }

    private func record(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    /// Listen would take the microphone's audio session and put its player over the button that
    /// stops the dictation.
    func testListenIsOffWhileDictating() {
        let app = launch(fixture: "1", ["HERDR_DICTATION_TIMEOUT": "1"])
        guard let mic = reachable(app, "composer-dictation") else {
            return XCTFail("no dictation button: \(app.debugDescription)")
        }
        mic.tap()
        let stop = app.buttons["Stop dictation"].firstMatch
        XCTAssertTrue(stop.exists(within: 5), app.debugDescription)

        // A disabled Listen control has a frame but no XCTest hit point. Tap its actual
        // position to check that the dictation keeps the audio session and stop button.
        let buttons = app.buttons.matching(identifier: "chat-listen")
        var target: (button: XCUIElement, frame: CGRect)?
        XCTAssertTrue(poll(5, every: 0.2) {
            for button in buttons.allElementsBoundByIndex.reversed() {
                if let frame = button.frameOnScreen {
                    target = (button, frame)
                    return true
                }
            }
            return false
        }, app.debugDescription)
        guard let target else { return }
        XCTAssertFalse(target.button.isEnabled, "Listen must be disabled while dictating")
        let origin = app.frame.origin
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: target.frame.midX - origin.x, dy: target.frame.midY - origin.y)).tap()
        let player = app.descendants(matching: .any)["listen-player"].firstMatch
        XCTAssertFalse(player.exists(within: 3), "Listen must not start over a dictation")
        // XCTest can report no hit point for the visible recording control.
        // Tap its on-screen center and require the upload alert to prove Stop worked.
        guard let stopFrame = stop.frameOnScreen else {
            return XCTFail("Stop dictation must still be on screen: \(app.debugDescription)")
        }
        record(app, "Listen - off while dictating")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: stopFrame.midX - origin.x, dy: stopFrame.midY - origin.y)).tap()
        // This dictation's upload fails, so its end shows as the alert.
        let later = app.alerts["Dictation"].buttons["Later"]
        XCTAssertTrue(later.exists(within: 5), app.debugDescription)
        later.tap()

        visibleListenButton(app).tap()
        XCTAssertTrue(player.exists(within: 5), "Listen works again once the dictation is over")
    }

    func testListenPlaysPausesStopsAndKeepsComposerDraft() {
        let app = launch(fixture: "1")

        // No autoplay: the mini player must not exist before the user taps Listen.
        let player = app.descendants(matching: .any)["listen-player"].firstMatch
        XCTAssertFalse(player.exists, "Mini player must stay hidden until Listen is tapped")

        // Keep a draft in the composer to prove Listen does not disturb it.
        let draft = app.textViews["terminal-reply-input"].firstMatch
        XCTAssertTrue(draft.exists(within: 8), app.debugDescription)
        draft.tap()
        draft.typeText("keep this draft")

        visibleListenButton(app).tap()

        XCTAssertTrue(player.exists(within: 5), app.debugDescription)
        let playPause = app.buttons["listen-play-pause"].firstMatch
        XCTAssertTrue(playPause.exists(within: 5), app.debugDescription)
        let status = app.staticTexts["listen-status"].firstMatch
        XCTAssertTrue(status.exists(within: 5), app.debugDescription)
        XCTAssertTrue(status.label.contains("Playing"), "Expected Playing status, got \(status.label)")
        // The composer turns into the player; the hidden composer keeps the draft.
        // XCUITest still reports the transparent UITextView as hittable, so assert what the user
        // sees instead: the player sits where the composer was and the keyboard is gone.
        let composerCenter = CGPoint(x: draft.frame.midX, y: draft.frame.midY)
        XCTAssertTrue(player.frame.contains(composerCenter),
                      "The player must take the composer's place: player \(player.frame), composer \(draft.frame)")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3),
                      "Listening must dismiss the keyboard")
        record(app, "Listen - playing")

        // Pause then resume.
        playPause.tap()
        XCTAssertTrue(poll(4, every: 0.1) { status.exists && status.label.contains("Paused") },
                      "Expected Paused status, got \(status.label)")

        playPause.tap()
        XCTAssertTrue(poll(4, every: 0.1) { status.exists && status.label.contains("Playing") },
                      "Expected Playing status after resume, got \(status.label)")

        // Stop hides the mini player.
        let stopButton = app.buttons["listen-stop"].firstMatch
        XCTAssertTrue(stopButton.exists(within: 3), app.debugDescription)
        stopButton.tap()
        XCTAssertTrue(poll(4, every: 0.1) { !player.exists }, "Mini player should disappear after Stop")

        // Composer draft remains untouched.
        XCTAssertEqual(draft.value as? String, "keep this draft")
    }

    func testListenFailureShowsRetryAndRecovers() {
        let app = launch(fixture: "fail")

        let player = app.descendants(matching: .any)["listen-player"].firstMatch
        XCTAssertFalse(player.exists, "Mini player must stay hidden before tap")

        visibleListenButton(app).tap()

        let retryButton = app.buttons["listen-retry"].firstMatch
        XCTAssertTrue(retryButton.exists(within: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["listen-device-voice"].firstMatch.exists, app.debugDescription)
        record(app, "Listen - failed")

        // Tapping Retry recovers and begins playback.
        retryButton.tap()
        let playPause = app.buttons["listen-play-pause"].firstMatch
        XCTAssertTrue(playPause.exists(within: 5), app.debugDescription)

        let stopButton = app.buttons["listen-stop"].firstMatch
        XCTAssertTrue(stopButton.exists(within: 3), app.debugDescription)
        stopButton.tap()
        XCTAssertTrue(poll(4, every: 0.1) { !player.exists }, "Mini player should disappear after Stop")
    }

    func testGuestListenSwapsComposerIntoPlayerAndKeepsDraft() {
        continueAfterFailure = false
        let app = XCUIApplication.launched(mock: "guestchat", environment: [
            "HERDR_STEADY_CARET": "1",
            "HERDR_MOCK_STILL": "1",
            "HERDR_LISTEN_FIXTURE": "1",
        ])
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 12), app.debugDescription)

        let player = app.descendants(matching: .any)["listen-player"].firstMatch
        XCTAssertFalse(player.exists, "Mini player must stay hidden until Listen is tapped")

        let draft = app.textViews["guest-composer-input"].firstMatch
        XCTAssertTrue(draft.exists(within: 8), app.debugDescription)
        draft.tap()
        draft.typeText("guest draft kept")

        visibleListenButton(app).tap()

        XCTAssertTrue(player.exists(within: 5), app.debugDescription)
        let playPause = app.buttons["listen-play-pause"].firstMatch
        XCTAssertTrue(playPause.exists(within: 5), app.debugDescription)
        let status = app.staticTexts["listen-status"].firstMatch
        XCTAssertTrue(status.exists(within: 5), app.debugDescription)
        XCTAssertTrue(status.label.contains("Playing"), "Expected Playing status, got \(status.label)")

        playPause.tap()
        XCTAssertTrue(poll(4, every: 0.1) { status.exists && status.label.contains("Paused") },
                      "Expected Paused status, got \(status.label)")

        let stopButton = app.buttons["listen-stop"].firstMatch
        XCTAssertTrue(stopButton.exists(within: 3), app.debugDescription)
        stopButton.tap()
        XCTAssertTrue(poll(4, every: 0.1) { !player.exists }, "Mini player should disappear after Stop")
        XCTAssertEqual(draft.value as? String, "guest draft kept")
    }

    func testListenWithoutKeyShowsSetupNoticeAndBothActions() {
        let app = launch(fixture: "no-key")

        let player = app.descendants(matching: .any)["listen-player"].firstMatch
        XCTAssertFalse(player.exists, "Mini player must stay hidden before Listen is tapped")

        visibleListenButton(app).tap()

        XCTAssertTrue(player.exists(within: 5), app.debugDescription)
        let status = app.staticTexts["listen-status"].firstMatch
        XCTAssertTrue(status.exists(within: 5), app.debugDescription)
        XCTAssertEqual(status.label, "To listen to replies, set up OpenRouter in Settings › Voice.")
        XCTAssertFalse(app.buttons["listen-play-pause"].firstMatch.exists,
                       "Listen without an OpenRouter key must not start playback")

        let openVoiceSettings = app.buttons["listen-open-voice-settings"].firstMatch
        let useDeviceVoice = app.buttons["listen-device-voice"].firstMatch
        let stopButton = app.buttons["listen-stop"].firstMatch
        XCTAssertTrue(openVoiceSettings.waitForHittable(timeout: 5), app.debugDescription)
        XCTAssertTrue(useDeviceVoice.waitForHittable(timeout: 5), app.debugDescription)
        XCTAssertTrue(stopButton.waitForHittable(timeout: 5), app.debugDescription)
        record(app, "Listen - needs setup")

        // Dismissable like the failed state, and tapping Listen again shows the notice again.
        stopButton.tap()
        XCTAssertTrue(poll(4, every: 0.1) { !player.exists }, "Setup notice should dismiss on stop")

        visibleListenButton(app).tap()
        XCTAssertTrue(useDeviceVoice.waitForHittable(timeout: 5), app.debugDescription)

        // Second action: reads this reply with the free on-device voice.
        useDeviceVoice.tap()
        let playPause = app.buttons["listen-play-pause"].firstMatch
        XCTAssertTrue(playPause.waitForHittable(timeout: 5), app.debugDescription)
        XCTAssertTrue(poll(4, every: 0.1) {
            status.exists && status.label.contains("Playing") && status.label.contains("Device voice")
        }, "Expected Playing · Device voice status, got \(status.label)")

        XCTAssertTrue(stopButton.waitForHittable(timeout: 5), app.debugDescription)
        stopButton.tap()
        XCTAssertTrue(poll(4, every: 0.1) { !player.exists }, "Player should dismiss on stop")

        // Primary action: opens Settings directly on the Voice page.
        visibleListenButton(app).tap()
        XCTAssertTrue(openVoiceSettings.waitForHittable(timeout: 5), app.debugDescription)
        openVoiceSettings.tap()

        let openRouterEngine = app.buttons["voice-engine-openrouter"].firstMatch
        XCTAssertTrue(openRouterEngine.waitForHittable(timeout: 8),
                      "Open Voice settings should land directly on Settings › Voice: \(app.debugDescription)")
        record(app, "Listen - opened Voice settings")
    }
}
