import AVFoundation
import HerdrKit
import XCTest
@testable import Herdr

final class ChatMediaPlayerTests: XCTestCase {
    @MainActor
    func testMediaResetWaitsForPlayAndRebuildsAtTheSamePositionAndSpeed() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try VoiceWAVEncoder.encodePCM16LE(Array(repeating: 0, count: 16_000)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let controller = ChatMediaPlayerController(url: url, kind: .audio, autoPlay: true)
        defer { controller.teardown() }
        controller.cycleSpeed()
        controller.seek(to: 0.25)
        let original = controller.player
        let item = try XCTUnwrap(original.currentItem)
        controller.playbackFailed(NSError(domain: AVFoundationErrorDomain, code: AVError.Code.mediaServicesWereReset.rawValue))
        controller.startIfPending()
        XCTAssertFalse(controller.isUnplayable)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertTrue(controller.player === original, "A failure must not trigger an automatic retry")
        controller.togglePlayPause()
        XCTAssertFalse(controller.player === original)
        XCTAssertFalse(try XCTUnwrap(controller.player.currentItem) === item)
        XCTAssertEqual(controller.currentTime, 0.25)
        XCTAssertEqual(controller.speed, 1.25)
        XCTAssertTrue(controller.isPlaying)
    }

    @MainActor
    func testOnlyBadMediaOrAMissingDecoderReplacesTheControls() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).webm")
        let controller = ChatMediaPlayerController(url: url, kind: .video, autoPlay: false)
        defer { controller.teardown() }
        let original = controller.player
        controller.playbackFailed(nil)
        XCTAssertFalse(controller.isUnplayable)
        controller.playbackFailed(NSError(domain: AVFoundationErrorDomain, code: AVError.Code.decoderTemporarilyUnavailable.rawValue))
        XCTAssertFalse(controller.isUnplayable)
        for code in [AVError.Code.fileFormatNotRecognized, .fileFailedToParse, .decodeFailed, .decoderNotFound] {
            controller.playbackFailed(NSError(domain: AVFoundationErrorDomain, code: code.rawValue))
            XCTAssertTrue(controller.isUnplayable, "\(code)")
            controller.play()
            XCTAssertFalse(controller.isPlaying)
            XCTAssertTrue(controller.player === original)
        }
    }
}
