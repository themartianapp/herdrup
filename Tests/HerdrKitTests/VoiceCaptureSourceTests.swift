import Foundation
import XCTest
@testable import HerdrKit

final class VoiceCaptureSourceTests: XCTestCase {
    private let requested = Date(timeIntervalSince1970: 1_800_000_000)

    private func decide(
        _ source: VoiceCaptureSource,
        after seconds: TimeInterval = 0,
        active: Bool = true,
        running: VoiceCaptureActivity = .none,
        obscured: Bool = false,
        composer: Bool = false,
        agents: Bool = true
    ) -> VoiceCaptureRequestPolicy.Decision {
        VoiceCaptureRequestPolicy.decide(source: source, requestedAt: requested,
                                         now: requested.addingTimeInterval(seconds),
                                         isAppActive: active, running: running, isObscured: obscured,
                                         hasActiveComposer: composer, hasAgents: agents)
    }

    func testOnlyTransmitterDrivenCapturesEndOnLinkLoss() {
        XCTAssertTrue(VoiceCaptureSource.djiMic.endsOnHardwareLinkLoss)
        XCTAssertTrue(VoiceCaptureSource.notification.endsOnHardwareLinkLoss)
        XCTAssertFalse(VoiceCaptureSource.intent.endsOnHardwareLinkLoss)
    }

    func testAComposerOnScreenTakesTheRequestOtherwiseACommandCapture() {
        for source in [VoiceCaptureSource.djiMic, .notification, .intent] {
            XCTAssertEqual(decide(source, composer: true), .start(.composer))
            XCTAssertEqual(decide(source, composer: true, agents: false), .start(.composer))
            XCTAssertEqual(decide(source), .start(.commandCapture))
        }
    }

    func testLaunchingSourcesWaitForTheAppAndTheRosterWithinTheirGrace() {
        let deadline = requested.addingTimeInterval(VoiceCaptureSource.notification.launchGrace)
        for source in [VoiceCaptureSource.notification, .intent] {
            XCTAssertEqual(decide(source, active: false), .wait(until: deadline))
            XCTAssertEqual(decide(source, agents: false), .wait(until: deadline))
            XCTAssertEqual(decide(source, after: source.launchGrace, active: false), .drop(.notActive))
            XCTAssertEqual(decide(source, after: source.launchGrace, agents: false), .drop(.noAgents))
        }
    }

    func testAPressInTheAppNeverWaitsAndNeverListensInTheBackground() {
        XCTAssertEqual(decide(.djiMic, active: false), .drop(.notActive))
        XCTAssertEqual(decide(.djiMic, agents: false), .drop(.noAgents))
    }

    func testARunningCaptureIsNeverReplaced() {
        for source in [VoiceCaptureSource.djiMic, .notification, .intent] {
            XCTAssertEqual(decide(source, running: .busy, composer: true), .drop(.busy))
        }
        XCTAssertEqual(decide(.djiMic, running: .commandCaptureListening), .drop(.busy))
    }

    /// A capture started from Shortcuts or Control Center has no transmitter to end it: invoking
    /// it again (or tapping the notification) finishes the listening capture instead of being
    /// dropped as busy. One already transcribing is left alone.
    func testInvokingAgainFinishesAListeningCommandCapture() {
        for source in [VoiceCaptureSource.intent, .notification] {
            XCTAssertEqual(decide(source, running: .commandCaptureListening), .finishRunning)
            XCTAssertEqual(decide(source, active: false, running: .commandCaptureListening, composer: true),
                           .finishRunning)
            XCTAssertEqual(decide(source, running: .busy), .drop(.busy))
        }
    }

    /// Under a full-screen cover (a guest invite) the listening notice and the composers are
    /// hidden: a launching request waits for the cover to go within its grace, and no request
    /// starts a capture behind it.
    func testAFullScreenCoverHoldsOrDropsTheRequest() {
        for source in [VoiceCaptureSource.notification, .intent] {
            let deadline = requested.addingTimeInterval(source.launchGrace)
            XCTAssertEqual(decide(source, obscured: true), .wait(until: deadline))
            XCTAssertEqual(decide(source, obscured: true, composer: true), .wait(until: deadline))
            XCTAssertEqual(decide(source, after: source.launchGrace, obscured: true), .drop(.obscured))
        }
        XCTAssertEqual(decide(.djiMic, obscured: true, composer: true), .drop(.obscured))
    }
}
