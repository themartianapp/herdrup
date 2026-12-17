import AVFoundation
import XCTest
@testable import Herdr

final class VoiceAudioCaptureTests: XCTestCase {
    @MainActor
    func testFailedRequestsKeepExactAudioUntilDeliveryOrExplicitRemoval() throws {
        let store = DictationRecoveryStore()
        XCTAssertNil(store.keep([]))
        let clip = try XCTUnwrap(store.keep(Array(repeating: -2, count: 16_000)))
        XCTAssertEqual(Array(clip.wav.suffix(4)), [254, 255, 254, 255])
        for _ in 0..<3 {
            XCTAssertTrue(store.begin(clip.id))
            XCTAssertFalse(store.begin(clip.id), "Must not submit a second paid request")
            store.discard(clip.id)
            store.finish(clip.id)
            XCTAssertEqual(store.clip(clip.id)?.wav, clip.wav)
        }
        let short = try XCTUnwrap(store.keep([1]))
        XCTAssertFalse(store.begin(short.id))
        XCTAssertEqual(Array(short.wav.suffix(2)), [1, 0], "Even a cut-off recording can be exported")
        for _ in 0..<6 { _ = store.keep([2]) }
        XCTAssertFalse(store.hasRoom)
        XCTAssertEqual(store.clip(clip.id)?.wav, clip.wav)
        store.discard(clip.id)
        XCTAssertTrue(store.hasRoom)
        XCTAssertNil(store.clip(clip.id))
        XCTAssertNotNil(store.clip(short.id))
    }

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
