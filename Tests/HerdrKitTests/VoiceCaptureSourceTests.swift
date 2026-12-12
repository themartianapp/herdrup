import Foundation
import XCTest
@testable import HerdrKit

final class VoiceCaptureSourceTests: XCTestCase {
    private let requested = Date(timeIntervalSince1970: 1_800_000_000)

    private func decide(
        _ source: VoiceCaptureSource,
        after seconds: TimeInterval = 0,
        active: Bool = true,
        idle: Bool = true,
        composer: Bool = false,
        agents: Bool = true
    ) -> VoiceCaptureRequestPolicy.Decision {
        VoiceCaptureRequestPolicy.decide(source: source, requestedAt: requested,
                                         now: requested.addingTimeInterval(seconds),
                                         isAppActive: active, isIdle: idle,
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
            XCTAssertEqual(decide(source, idle: false, composer: true), .drop(.busy))
        }
    }
}
