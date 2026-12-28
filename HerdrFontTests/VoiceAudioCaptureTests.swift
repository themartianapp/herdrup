import AVFoundation
import XCTest
@testable import Herdr

final class VoiceAudioCaptureTests: XCTestCase {
    @MainActor
    func testFailedRequestsKeepExactAudioUntilDeliveryOrExplicitRemoval() throws {
        let store = DictationRecoveryStore()
        XCTAssertNil(store.keep([], hitLimit: false))
        let clip = try XCTUnwrap(store.keep(Array(repeating: -2, count: 16_000), hitLimit: false))
        XCTAssertEqual(Array(clip.wav.suffix(4)), [254, 255, 254, 255])
        for _ in 0..<3 {
            XCTAssertTrue(store.begin(clip.id))
            XCTAssertFalse(store.begin(clip.id), "Must not submit a second paid request")
            store.discard(clip.id)
            store.finish(clip.id)
            XCTAssertEqual(store.clip(clip.id)?.wav, clip.wav)
        }
        for _ in 0..<12 {
            XCTAssertNil(store.keep([1], hitLimit: false), "Accidental taps must not consume recovery slots")
            let command = try XCTUnwrap(store.keep(Array(repeating: 3, count: 8_000), hitLimit: false))
            XCTAssertTrue(store.begin(command.id))
            store.discardCommand(command.id)
            store.finish(command.id, transcript: "late command")
            XCTAssertTrue(store.hasRoom)
            XCTAssertTrue(store.recovered.isEmpty)
        }
        XCTAssertEqual(store.clips.map(\.id), [clip.id])
        XCTAssertTrue(store.begin(clip.id))
        store.finish(clip.id, transcript: "Recovered")
        XCTAssertFalse(store.begin(clip.id), "Returning to Settings must not offer a second paid retry")
        XCTAssertNil(store.clip(clip.id))
        XCTAssertEqual(store.recovered.first?.text, "Recovered")
        store.discard(clip.id)
        XCTAssertTrue(store.recovered.isEmpty)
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
