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

    /// The device voice reads each utterance at the rate it was queued with, so the speed button
    /// has to queue the rest of the reply again, from the word being spoken.
    @MainActor
    func testSpeedButtonChangesTheDeviceVoiceWhileItReads() async throws {
        let suite = "VoiceAudioCaptureTests.speed"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let voice = SilentVoice()
        let listener = ReplyListener(defaults: defaults, speechSynthesizer: voice)
        listener.listen(id: "reply", text: "One two three four")
        listener.useDeviceVoice()
        defer { listener.stop() }
        let whole = try XCTUnwrap(voice.queued.first)

        voice.say("three")
        try await settle { listener.progress > 0 }
        let progress = listener.progress
        listener.cycleSpeed()
        XCTAssertEqual(voice.queued.count, 2, "a new speed must reach the voice that is reading")
        let rest = try XCTUnwrap(voice.queued.last)
        XCTAssertTrue(rest.speechString.hasPrefix("three four"), rest.speechString)
        XCTAssertGreaterThan(rest.rate, whole.rate)

        // The stopped utterance may still report its end; the reply goes on.
        voice.delegate?.speechSynthesizer?(voice, didFinish: whole)
        voice.say("four")
        try await settle { listener.progress > progress }
        XCTAssertEqual(listener.state, .playing)
        XCTAssertGreaterThan(listener.progress, progress)

        // A speed picked while paused holds from Play on.
        listener.pause()
        listener.cycleSpeed()
        XCTAssertEqual(voice.queued.count, 2, "a paused reply stays silent")
        listener.resume()
        XCTAssertEqual(voice.queued.count, 3)
        let last = try XCTUnwrap(voice.queued.last)
        XCTAssertTrue(last.speechString.hasPrefix("four"), last.speechString)
        XCTAssertGreaterThan(last.rate, rest.rate)
    }

    /// Proof only: the system's own voice goes on after a new speed, also after a pause.
    @MainActor
    func testProofTheSystemVoiceGoesOnAtANewSpeed() async throws {
        let suite = "VoiceAudioCaptureTests.system"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let listener = ReplyListener(defaults: defaults)
        listener.listen(id: "reply", text: "One two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen")
        listener.useDeviceVoice()
        defer { listener.stop() }
        for _ in 0..<8 where listener.progress == 0 { try await settle { listener.progress > 0 } }
        XCTAssertGreaterThan(listener.progress, 0, "the voice never spoke")
        listener.cycleSpeed()
        let first = listener.progress
        try await settle { listener.progress > first }
        XCTAssertGreaterThan(listener.progress, first, "silent after a new speed")
        listener.pause()
        listener.cycleSpeed()
        try await Task.sleep(nanoseconds: 500_000_000)
        let second = listener.progress
        XCTAssertEqual(listener.state, .paused)
        listener.resume()
        try await settle { listener.progress > second }
        XCTAssertGreaterThan(listener.progress, second, "silent after Play at a new speed")
        for _ in 0..<10 where listener.state != .idle { try await settle { listener.state == .idle } }
        XCTAssertEqual(listener.state, .idle, "the reply must end")
    }

    /// The listener hears of the voice's progress a main-actor turn later.
    @MainActor
    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

/// A synthesizer that says only what the test tells it to.
private final class SilentVoice: AVSpeechSynthesizer {
    private(set) var queued: [AVSpeechUtterance] = []
    private var paused = false

    override var isSpeaking: Bool { !queued.isEmpty }
    override var isPaused: Bool { paused }

    override func speak(_ utterance: AVSpeechUtterance) {
        queued.append(utterance)
        paused = false
    }

    override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool { true }

    override func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        paused = true
        return true
    }

    override func continueSpeaking() -> Bool {
        paused = false
        return true
    }

    /// Reaches `word` in the newest utterance.
    func say(_ word: String) {
        guard let utterance = queued.last else { return }
        delegate?.speechSynthesizer?(self, willSpeakRangeOfSpeechString:
            (utterance.speechString as NSString).range(of: word), utterance: utterance)
    }
}
