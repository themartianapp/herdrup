import Foundation
import XCTest
@testable import HerdrKit

final class DJIMicBackgroundPressPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testOnScreenAppRoutesEveryEdgeInAppSoARunningDictationStaysStoppable() {
        for activity in [DJIMicAppActivity.active, .inactive] {
            for edge in [DJIMicButtonEdge.started, .stopped] {
                XCTAssertEqual(
                    DJIBackgroundPressPolicy.decide(edge: edge, activity: activity, lastPostedAt: nil, now: now),
                    .routeInApp
                )
            }
        }
    }

    func testRisingEdgeInTheBackgroundPostsAndFallingEdgeNeverDoes() {
        XCTAssertEqual(
            DJIBackgroundPressPolicy.decide(edge: .started, activity: .background, lastPostedAt: nil, now: now),
            .postNotification
        )
        XCTAssertEqual(
            DJIBackgroundPressPolicy.decide(edge: .stopped, activity: .background, lastPostedAt: nil, now: now),
            .skip(.fallingEdge)
        )
    }

    func testAtMostOneNotificationPerFiveSeconds() {
        let justUnder = now.addingTimeInterval(-4.9)
        let exactly = now.addingTimeInterval(-5)
        XCTAssertEqual(
            DJIBackgroundPressPolicy.decide(edge: .started, activity: .background, lastPostedAt: justUnder, now: now),
            .skip(.rateLimited)
        )
        XCTAssertEqual(
            DJIBackgroundPressPolicy.decide(edge: .started, activity: .background, lastPostedAt: exactly, now: now),
            .postNotification
        )
    }

    func testDictationNotificationTapIsRecognisedButNeverOverridesAGuestPush() {
        XCTAssertEqual(PushTapTarget(userInfo: VoiceDictationNotification.userInfo), .voiceDictation)
        XCTAssertEqual(PushTapTarget(userInfo: ["herdr_voice": "other"]), PushTapTarget.none)
        let guestCarryingVoiceKey: [AnyHashable: Any] = ["herdr_guest": ["host_id": ""], "herdr_voice": "dictate"]
        XCTAssertEqual(PushTapTarget(userInfo: guestCarryingVoiceKey), .droppedGuest)
    }
}

final class DJIMicBackgroundLinkPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func action(
        _ activity: DJIMicAppActivity = .background,
        keepListening: Bool,
        hasSavedDevice: Bool = true,
        link: DJIMicLinkStatus,
        lastArmedAt: Date? = nil
    ) -> DJIMicBackgroundLinkPolicy.Action {
        DJIMicBackgroundLinkPolicy.action(activity: activity, keepListening: keepListening,
                                          hasSavedDevice: hasSavedDevice, link: link,
                                          lastArmedAt: lastArmedAt, now: now)
    }

    func testForegroundAndInactiveLeaveTheLinkToTheForegroundFlow() {
        for activity in [DJIMicAppActivity.active, .inactive] {
            for link in [DJIMicLinkStatus.connected, .connecting, .waitingToRetry, .disconnected] {
                XCTAssertEqual(action(activity, keepListening: true, link: link), .none)
                XCTAssertEqual(action(activity, keepListening: false, link: link), .none)
            }
        }
    }

    func testKeepListeningArmsASystemConnectForALostLinkAndRateLimitsIt() {
        XCTAssertEqual(action(keepListening: true, link: .waitingToRetry), .armPendingConnect)
        XCTAssertEqual(action(keepListening: true, link: .disconnected), .armPendingConnect)
        XCTAssertEqual(action(keepListening: true, link: .connected), .none)
        XCTAssertEqual(action(keepListening: true, link: .connecting), .none)
        XCTAssertEqual(action(keepListening: true, link: .waitingToRetry, lastArmedAt: now.addingTimeInterval(-5)),
                       .none, "a connect that fails at once must not spin")
        XCTAssertEqual(action(keepListening: true, link: .waitingToRetry,
                              lastArmedAt: now.addingTimeInterval(-DJIMicBackgroundLinkPolicy.rearmInterval)),
                       .armPendingConnect)
    }

    func testDefaultOffKeepsAConnectionButPausesRetriesUntilForeground() {
        XCTAssertEqual(action(keepListening: false, link: .connected), .none)
        XCTAssertEqual(action(keepListening: false, link: .disconnected), .none)
        XCTAssertEqual(action(keepListening: false, link: .waitingToRetry), .pauseUntilForeground)
        XCTAssertEqual(action(keepListening: false, link: .connecting), .pauseUntilForeground)
    }

    func testNothingHappensWithoutASavedMic() {
        XCTAssertEqual(action(keepListening: true, hasSavedDevice: false, link: .disconnected), .none)
        XCTAssertEqual(action(keepListening: false, hasSavedDevice: false, link: .waitingToRetry), .none)
    }
}

final class DJIMicBackgroundListeningPreferenceTests: XCTestCase {
    func testDefaultsOffAndPersistsAcrossLoads() {
        let suite = "dev.herdr.tests.djiMic.background.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = DJIMicPreferences.load(from: defaults)
        XCTAssertFalse(fresh.backgroundListening)
        XCTAssertFalse(fresh.keepsListeningInBackground)

        var prefs = fresh
        prefs.setEnabled(true)
        prefs.setBackgroundListening(true)
        prefs.save(to: defaults)
        let reloaded = DJIMicPreferences.load(from: defaults)
        XCTAssertTrue(reloaded.backgroundListening)
        XCTAssertTrue(reloaded.keepsListeningInBackground)

        prefs.setBackgroundListening(false)
        prefs.save(to: defaults)
        XCTAssertFalse(DJIMicPreferences.load(from: defaults).backgroundListening)
    }

    func testOnlyAppliesWhileDJIMicIsEnabledAndSurvivesDisabling() {
        var prefs = DJIMicPreferences(enabled: true, backgroundListening: true)
        XCTAssertTrue(prefs.keepsListeningInBackground)
        prefs.setEnabled(false)
        XCTAssertFalse(prefs.keepsListeningInBackground)
        XCTAssertTrue(prefs.backgroundListening, "re-enabling DJI Mic restores the choice")
    }
}
