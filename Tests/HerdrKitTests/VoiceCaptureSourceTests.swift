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
        XCTAssertFalse(VoiceCaptureSource.keyboard.endsOnHardwareLinkLoss)
    }

    func testAComposerOnScreenTakesTheRequestOtherwiseACommandCapture() {
        for source in [VoiceCaptureSource.djiMic, .notification, .intent, .keyboard] {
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
        for source in [VoiceCaptureSource.djiMic, .keyboard] {
            XCTAssertEqual(decide(source, active: false), .drop(.notActive), "\(source)")
            XCTAssertEqual(decide(source, agents: false), .drop(.noAgents), "\(source)")
            XCTAssertEqual(decide(source, obscured: true), .drop(.obscured), "\(source)")
        }
    }

    func testARunningCaptureIsNeverReplaced() {
        for source in [VoiceCaptureSource.djiMic, .notification, .intent, .keyboard] {
            XCTAssertEqual(decide(source, running: .busy, composer: true), .drop(.busy))
        }
        XCTAssertEqual(decide(.djiMic, running: .commandCaptureListening), .drop(.busy))
    }

    /// A capture started from Shortcuts or Control Center has no transmitter to end it: invoking
    /// it again (or tapping the notification) finishes the listening capture instead of being
    /// dropped as busy. One already transcribing is left alone.
    func testInvokingAgainFinishesAListeningCommandCapture() {
        for source in [VoiceCaptureSource.intent, .notification, .keyboard] {
            XCTAssertEqual(decide(source, running: .commandCaptureListening), .finishRunning)
            XCTAssertEqual(decide(source, active: false, running: .commandCaptureListening, composer: true),
                           .finishRunning)
            XCTAssertEqual(decide(source, running: .busy), .drop(.busy))
        }
    }

    /// Under a presentation (a sheet, a full-screen cover, an alert) the listening notice is
    /// hidden: a launching request waits for it to go within its grace, and no request starts a
    /// command capture behind it.
    func testAPresentationHoldsOrDropsACommandCapture() {
        for source in [VoiceCaptureSource.notification, .intent] {
            let deadline = requested.addingTimeInterval(source.launchGrace)
            XCTAssertEqual(decide(source, obscured: true), .wait(until: deadline))
            XCTAssertEqual(decide(source, after: source.launchGrace, obscured: true), .drop(.obscured))
        }
        XCTAssertEqual(decide(.djiMic, obscured: true), .drop(.obscured))
    }

    /// A composer that takes the hardware is on screen, inside the presentation if one is up
    /// (a covered composer gives the hardware up): it dictates, as a direct transmitter press does.
    func testAComposerOnAPresentationTakesTheRequest() {
        for source in [VoiceCaptureSource.djiMic, .notification, .intent, .keyboard] {
            XCTAssertEqual(decide(source, obscured: true, composer: true), .start(.composer), "\(source)")
        }
    }

    /// The owner's report (2026-12-13): a start that failed twice the same way left the capture
    /// record behind with its engine idle, and every later press was dropped as "busy". What runs
    /// is the engine's state; a leftover record runs nothing, so the next press starts.
    func testWhatRunsComesFromTheEngineNotALeftoverCapture() {
        for engine in [SpeechDictationState.idle, .denied, .unavailable] {
            XCTAssertEqual(VoiceCaptureActivity(engine: engine, hasCapture: true), .none, "\(engine)")
            XCTAssertEqual(VoiceCaptureActivity(engine: engine, hasCapture: false), .none, "\(engine)")
            XCTAssertEqual(decide(.djiMic, running: VoiceCaptureActivity(engine: engine, hasCapture: true)),
                           .start(.commandCapture), "\(engine)")
        }
        for engine in [SpeechDictationState.requesting, .recording] {
            XCTAssertEqual(VoiceCaptureActivity(engine: engine, hasCapture: true), .commandCaptureListening)
            XCTAssertEqual(VoiceCaptureActivity(engine: engine, hasCapture: false), .busy)
        }
        XCTAssertEqual(VoiceCaptureActivity(engine: .transcribing, hasCapture: true), .busy)
        XCTAssertEqual(VoiceCaptureActivity(engine: .transcribing, hasCapture: false), .busy)
    }
}
