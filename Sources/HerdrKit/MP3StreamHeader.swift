import Foundation

/// Fixes the length that players read from an MP3 made of several encoded segments glued
/// together, as OpenRouter's Kokoro speech endpoint returns for longer text.
///
/// Every segment starts with its own Xing/Info frame. `AVAudioPlayer` trusts the first one, so
/// a 34 s reply reports the first segment's 2–5 s as its `duration` and clamps `currentTime` to
/// it. `normalizedForPlayback` rewrites the first Xing frame's frame count, byte count and seek
/// table to cover the whole stream. Audio frames are never touched; anything that is not a
/// Layer III stream led by a Xing frame comes back unchanged.
public enum MP3StreamHeader {
    /// What a frame walk of the stream found.
    public struct Scan: Equatable, Sendable {
        /// Byte offset of the first frame (after any leading ID3v2 tag).
        public var firstFrameOffset: Int
        /// Byte offset of the first frame's Xing/Info tag, if it carries one.
        public var leadingTagOffset: Int?
        /// Frames after the leading Xing/Info frame (later segments' tag frames included: the
        /// decoder plays them as a few milliseconds of silence).
        public var audioFrames: Int
        /// Bytes from the first frame to the end of the last whole frame.
        public var streamBytes: Int
        /// Xing/Info frames found anywhere in the stream.
        public var tagFrames: Int
        public var sampleRate: Int
        public var samplesPerFrame: Int

        /// Playing time of the audio frames, in seconds.
        public var duration: TimeInterval {
            sampleRate > 0 ? Double(audioFrames * samplesPerFrame) / Double(sampleRate) : 0
        }
    }

    /// The stream with its leading Xing/Info frame rewritten to describe every frame, or `data`
    /// itself when it needs no change or is not an MP3 this understands.
    public static func normalizedForPlayback(_ data: Data) -> Data {
        guard let scan = scan(data), let tag = scan.leadingTagOffset, scan.tagFrames > 1 else { return data }
        var bytes = [UInt8](data)
        let flags = readUInt32(bytes, tag + 4)
        var field = tag + 8
        if flags & 0x1 != 0 {
            writeUInt32(&bytes, field, UInt32(clamping: scan.audioFrames))
            field += 4
        }
        if flags & 0x2 != 0 {
            writeUInt32(&bytes, field, UInt32(clamping: scan.streamBytes))
            field += 4
        }
        if flags & 0x4 != 0, field + 100 <= bytes.count {
            // A linear table: byte position grows with time. Good enough for scrubbing speech
            // and never points past the end like the first segment's table would.
            for i in 0..<100 {
                bytes[field + i] = UInt8(i * 256 / 100)
            }
        }
        return Data(bytes)
    }

    /// Walks the MPEG audio frames of `data`. Nil when it does not start (after an optional
    /// ID3v2 tag) with a Layer III frame header.
    public static func scan(_ data: Data) -> Scan? {
        let bytes = [UInt8](data)
        var offset = id3v2Length(bytes)
        guard let first = FrameHeader(bytes, offset) else { return nil }
        let firstOffset = offset
        var result = Scan(firstFrameOffset: firstOffset, leadingTagOffset: nil, audioFrames: 0,
                          streamBytes: 0, tagFrames: 0, sampleRate: first.sampleRate,
                          samplesPerFrame: first.samplesPerFrame)
        var isFirst = true
        while offset < bytes.count {
            guard let header = FrameHeader(bytes, offset),
                  header.sampleRate == first.sampleRate,
                  header.samplesPerFrame == first.samplesPerFrame else {
                // Not a frame here: an ID3 tag between segments or a stray byte. Resync on the
                // next header that is followed by another header (or the end of the data).
                guard let next = resync(bytes, from: offset + 1, like: first) else { break }
                offset = next
                continue
            }
            guard offset + header.length <= bytes.count else { break }
            let tag = offset + 4 + header.sideInfoLength
            let isTag = hasTag(bytes, tag)
            if isTag { result.tagFrames += 1 }
            if isFirst && isTag {
                result.leadingTagOffset = tag
            } else {
                result.audioFrames += 1
            }
            isFirst = false
            offset += header.length
            result.streamBytes = offset - firstOffset
        }
        return result
    }

    // MARK: - Frames

    private struct FrameHeader {
        let length: Int
        let sampleRate: Int
        let samplesPerFrame: Int
        let sideInfoLength: Int

        init?(_ b: [UInt8], _ i: Int) {
            guard i >= 0, i + 4 <= b.count, b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return nil }
            let version = (b[i + 1] >> 3) & 0x3 // 0: 2.5, 2: 2, 3: 1
            let layer = (b[i + 1] >> 1) & 0x3   // 1: Layer III
            let bitrateIndex = Int(b[i + 2] >> 4)
            let rateIndex = Int((b[i + 2] >> 2) & 0x3)
            let padding = Int((b[i + 2] >> 1) & 0x1)
            let mono = (b[i + 3] >> 6) == 0x3
            guard version != 1, layer == 1, bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
            let mpeg1 = version == 3
            let kbps = mpeg1 ? Self.mpeg1Rates[bitrateIndex] : Self.mpeg2Rates[bitrateIndex]
            let baseRate = [44100, 48000, 32000][rateIndex]
            sampleRate = version == 3 ? baseRate : (version == 2 ? baseRate / 2 : baseRate / 4)
            samplesPerFrame = mpeg1 ? 1152 : 576
            length = (mpeg1 ? 144 : 72) * kbps * 1000 / sampleRate + padding
            sideInfoLength = mpeg1 ? (mono ? 17 : 32) : (mono ? 9 : 17)
            guard length > 4 else { return nil }
        }

        static let mpeg1Rates = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        static let mpeg2Rates = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
    }

    private static func resync(_ b: [UInt8], from start: Int, like first: FrameHeader) -> Int? {
        var i = start
        while i + 4 <= b.count {
            if let h = FrameHeader(b, i), h.sampleRate == first.sampleRate,
               h.samplesPerFrame == first.samplesPerFrame {
                let next = i + h.length
                if next == b.count || FrameHeader(b, next) != nil { return i }
            }
            i += 1
        }
        return nil
    }

    private static func hasTag(_ b: [UInt8], _ i: Int) -> Bool {
        guard i >= 0, i + 8 <= b.count else { return false }
        let id = (b[i], b[i + 1], b[i + 2], b[i + 3])
        return id == (0x58, 0x69, 0x6E, 0x67) || id == (0x49, 0x6E, 0x66, 0x6F) // "Xing" / "Info"
    }

    /// Length of a leading ID3v2 tag (header, synchsafe size, optional footer), or 0.
    private static func id3v2Length(_ b: [UInt8]) -> Int {
        guard b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return 0 }
        let size = b[6...9].reduce(0) { ($0 << 7) | Int($1 & 0x7F) }
        let footer = b[5] & 0x10 != 0 ? 10 : 0
        return min(b.count, 10 + size + footer)
    }

    private static func readUInt32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= b.count else { return 0 }
        return b[i..<i + 4].reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func writeUInt32(_ b: inout [UInt8], _ i: Int, _ v: UInt32) {
        guard i >= 0, i + 4 <= b.count else { return }
        b[i] = UInt8(v >> 24); b[i + 1] = UInt8((v >> 16) & 0xFF)
        b[i + 2] = UInt8((v >> 8) & 0xFF); b[i + 3] = UInt8(v & 0xFF)
    }
}
