import XCTest
@testable import HerdrKit

final class MP3StreamHeaderTests: XCTestCase {
    /// MPEG-2 Layer III, 64 kbps, 24 kHz, mono: Kokoro's output on OpenRouter. 192-byte frames.
    private static let kokoroHeader: [UInt8] = [0xFF, 0xF3, 0x84, 0xC4]
    /// MPEG-1 Layer III, 128 kbps, 44.1 kHz, joint stereo, padded: 418-byte frames.
    private static let mpeg1Header: [UInt8] = [0xFF, 0xFB, 0x92, 0x44]

    private struct Format {
        let header: [UInt8]
        let length: Int
        let sideInfo: Int
        let sampleRate: Int
        let samplesPerFrame: Int
    }

    private static let kokoro = Format(header: kokoroHeader, length: 192, sideInfo: 9, sampleRate: 24000, samplesPerFrame: 576)
    private static let mpeg1 = Format(header: mpeg1Header, length: 418, sideInfo: 32, sampleRate: 44100, samplesPerFrame: 1152)

    private func audioFrame(_ f: Format, _ rng: inout SplitMix) -> [UInt8] {
        f.header + (0..<(f.length - 4)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
    }

    /// A segment's leading Xing frame describing only its own `frames` audio frames.
    private func tagFrame(_ f: Format, frames: Int, info: Bool = false) -> [UInt8] {
        var b = f.header + [UInt8](repeating: 0, count: f.sideInfo)
        b += info ? Array("Info".utf8) : Array("Xing".utf8)
        b += [0, 0, 0, 0x0F]
        b += be(UInt32(frames)) + be(UInt32((frames + 1) * f.length))
        b += (0..<100).map { UInt8($0 * 2) }
        b += [UInt8](repeating: 0, count: f.length - b.count)
        return b
    }

    private func be(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

    private func id3(_ payload: Int) -> [UInt8] {
        let size = [(payload >> 21) & 0x7F, (payload >> 14) & 0x7F, (payload >> 7) & 0x7F, payload & 0x7F].map(UInt8.init)
        return Array("ID3".utf8) + [4, 0, 0] + size + [UInt8](repeating: 0x20, count: payload)
    }

    private func readField(_ b: [UInt8], _ i: Int) -> Int { b[i..<i + 4].reduce(0) { ($0 << 8) | Int($1) } }

    // The shape OpenRouter returned for a 34 s reply: 6 segments, each led by its own Xing frame.
    func testGluedSegmentsReportTheWholeStreamNotTheFirstSegment() throws {
        var rng = SplitMix(seed: 1)
        let f = Self.kokoro
        let counts = [209, 213, 270, 261, 243, 213]
        var stream: [UInt8] = []
        for n in counts {
            stream += tagFrame(f, frames: n)
            for _ in 0..<n { stream += audioFrame(f, &rng) }
        }
        let fixed = [UInt8](MP3StreamHeader.normalizedForPlayback(Data(stream)))
        XCTAssertEqual(fixed.count, stream.count)
        // 1409 audio frames plus 5 later tag frames the decoder plays as silence.
        let tag = 4 + f.sideInfo
        XCTAssertEqual(readField(fixed, tag + 8), 1409 + 5)
        XCTAssertEqual(readField(fixed, tag + 12), stream.count)
        let scan = try XCTUnwrap(MP3StreamHeader.scan(Data(fixed)))
        XCTAssertEqual(scan.duration, Double(1414 * 576) / 24000, accuracy: 0.001)
        XCTAssertGreaterThan(scan.duration, 33)
        // Only the first tag's fields and seek table changed.
        XCTAssertEqual(Array(fixed[(tag + 16 + 100)...]), Array(stream[(tag + 16 + 100)...]))
    }

    func testSingleSegmentAndNonMP3DataComeBackUnchanged() {
        var rng = SplitMix(seed: 2)
        let f = Self.kokoro
        var single = tagFrame(f, frames: 20)
        for _ in 0..<20 { single += audioFrame(f, &rng) }
        XCTAssertEqual(MP3StreamHeader.normalizedForPlayback(Data(single)), Data(single))
        let wav = Data("RIFF\u{0}\u{0}\u{0}\u{0}WAVEfmt ".utf8) + Data(repeating: 0, count: 64)
        XCTAssertEqual(MP3StreamHeader.normalizedForPlayback(wav), wav)
        XCTAssertNil(MP3StreamHeader.scan(wav))
        XCTAssertEqual(MP3StreamHeader.normalizedForPlayback(Data()), Data())
    }

    /// Seeded property test: random glued streams (both formats, Xing or Info tags, leading and
    /// in-between ID3 tags, stray bytes, a truncated tail) and random non-MP3 bytes.
    func testRandomStreamsKeepAudioBytesAndCountEveryFrame() {
        var rng = SplitMix(seed: 0x5EED_1218)
        for round in 0..<300 {
            let f = rng.next() % 2 == 0 ? Self.kokoro : Self.mpeg1
            let segments = Int(rng.next() % 6) + 1
            var stream: [UInt8] = []
            if rng.next() % 3 == 0 { stream += id3(Int(rng.next() % 300)) }
            let firstFrame = stream.count
            var expectedFrames = 0
            for s in 0..<segments {
                if s > 0, rng.next() % 4 == 0 { stream += id3(Int(rng.next() % 64) + 1) }
                if s > 0, rng.next() % 5 == 0 { stream += [0x00, 0x11, 0x22] }
                let n = Int(rng.next() % 40)
                stream += tagFrame(f, frames: n, info: rng.next() % 2 == 0)
                if s > 0 { expectedFrames += 1 }
                for _ in 0..<n { stream += audioFrame(f, &rng) }
                expectedFrames += n
            }
            let truncated = rng.next() % 4 == 0
            if truncated { stream += Array(audioFrame(f, &rng).prefix(Int(rng.next() % UInt64(f.length - 1)) + 1)) }

            let input = Data(stream)
            let output = [UInt8](MP3StreamHeader.normalizedForPlayback(input))
            XCTAssertEqual(output.count, stream.count, "round \(round)")
            let tag = firstFrame + 4 + f.sideInfo
            if segments == 1 {
                XCTAssertEqual(output, stream, "round \(round): one segment needs no change")
                continue
            }
            XCTAssertEqual(readField(output, tag + 8), expectedFrames, "round \(round)")
            XCTAssertEqual(Array(output[..<(tag + 8)]), Array(stream[..<(tag + 8)]), "round \(round)")
            XCTAssertEqual(Array(output[(tag + 116)...]), Array(stream[(tag + 116)...]), "round \(round)")
            let scan = MP3StreamHeader.scan(Data(output))
            XCTAssertEqual(scan?.audioFrames, expectedFrames, "round \(round)")
            XCTAssertEqual(scan?.sampleRate, f.sampleRate, "round \(round)")
            XCTAssertEqual(scan?.samplesPerFrame, f.samplesPerFrame, "round \(round)")
        }
        for round in 0..<200 {
            let junk = Data((0..<Int(rng.next() % 2000)).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
            XCTAssertEqual(MP3StreamHeader.normalizedForPlayback(junk).count, junk.count, "junk round \(round)")
        }
    }
}

private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
