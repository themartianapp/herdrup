import AVFoundation
import XCTest
@testable import Herdr

final class VoiceAudioCaptureTests: XCTestCase {
    func testAVFAudioRejectsInvalidTapWithoutAbortingDictation() {
        // Use a mixer, not a live microphone, so the test needs no recording permission.
        // A second tap on the same bus raises a real AVFAudio NSException.
        let engine = AVAudioEngine()
        let node = engine.mainMixerNode
        guard VoiceAudioCaptureSession.installTap(on: node, tap: { _ in }) else {
            return XCTFail("The first tap must install on a fresh mixer")
        }
        defer { node.removeTap(onBus: 0) }
        XCTAssertFalse(VoiceAudioCaptureSession.installTap(on: node, tap: { _ in }))
    }
}
