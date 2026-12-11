import DJIMicProtocol
import Foundation
import XCTest

/// Deterministic seeded property and fuzz tests for DUML parsing, CRC validation,
/// button edge detection, and capture log parsing.
final class DJIMicFuzzTests: XCTestCase {
    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        mutating func nextByte() -> UInt8 {
            UInt8(truncatingIfNeeded: next())
        }

        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(next() % span)
        }
    }

    /// Every single one of the 384 bits in a real captured 48-byte telemetry frame must cause
    /// strict parse/CRC rejection if flipped.
    func testEverySingleBitFlipInValidTelemetryFrameIsRejected() throws {
        // Real telemetry frame from capture line 83 (recording = true, seq = 0xD572)
        let realHex = "55 30 04 97 3a 02 72 d5 00 5b 03 03 20 00 02 00 00 00 00 1a 90 29 04 11 00 78 00 00 3d 02 3c 02 e0 00 19 01 01 00 00 00 00 03 00 03 00 00 da e6"
        let validBytes = realHex.split(separator: " ").compactMap { UInt8($0, radix: 16) }
        XCTAssertEqual(validBytes.count, 48)

        let baseline = try DJIMicTelemetry(data: Data(validBytes))
        XCTAssertTrue(baseline.isRecording)
        XCTAssertEqual(baseline.sequence, 0xD572)

        for byteIndex in 0..<validBytes.count {
            for bit in 0..<8 {
                var mutated = validBytes
                mutated[byteIndex] ^= (1 << bit)
                XCTAssertThrowsError(
                    try DUMLFrame(data: Data(mutated)),
                    "Single-bit flip at byte \(byteIndex), bit \(bit) MUST be rejected"
                )
            }
        }
    }

    /// Runs 300 deterministic randomized boundary, truncated, corrupted, and valid-header inputs
    /// through `DUMLFrame`, `DJIMicTelemetry`, `DJIMicDeviceInfo`, and `DJIMicButtonDetector`,
    /// asserting zero crashes, strict invariant preservation, and bounded linear execution time.
    func testSeededFuzz300BoundaryAndMutatedInputs() {
        var rng = SplitMix64(seed: 0x0D11_B1E3_2026_1211)
        var detector = DJIMicButtonDetector()
        let start = Date()

        let baseTelemetry = Array(DJIMicProtocolUnitTests.makeValidTelemetryData(sequence: 0x4242, flags: 0x01))

        for iteration in 0..<300 {
            let input: Data
            let kind = iteration % 6

            switch kind {
            case 0:
                // Completely random bytes of boundary lengths (0..128)
                let length = iteration < 30 ? (iteration % 16) : rng.nextInt(in: 0...128)
                var bytes: [UInt8] = []
                bytes.reserveCapacity(length)
                for _ in 0..<length {
                    bytes.append(rng.nextByte())
                }
                input = Data(bytes)

            case 1:
                // Valid SOF + valid CRC-8 header with arbitrary 10-bit declared length and mismatched actual length
                let declaredLength = rng.nextInt(in: 0...1023)
                let actualLength = rng.nextInt(in: 4...96)
                var bytes = (0..<actualLength).map { _ in rng.nextByte() }
                bytes[0] = 0x55
                bytes[1] = UInt8(declaredLength & 0xFF)
                bytes[2] = UInt8(((rng.nextInt(in: 0...63)) << 2) | ((declaredLength >> 8) & 0x03))
                bytes[3] = DUMLCRC.crc8(bytes[0..<3])
                input = Data(bytes)

            case 2:
                // Truncated slice of a valid 48-byte telemetry frame (length 0..47)
                let cut = rng.nextInt(in: 0...47)
                input = Data(baseTelemetry.prefix(cut))

            case 3:
                // Multi-bit corrupted telemetry frame (1..6 byte corruptions)
                var mutated = baseTelemetry
                let flips = rng.nextInt(in: 1...6)
                for _ in 0..<flips {
                    let pos = rng.nextInt(in: 0...(mutated.count - 1))
                    mutated[pos] ^= max(1, rng.nextByte())
                }
                input = Data(mutated)

            case 4:
                // Valid DUML frame with random length (13..80), random cmdSet/cmdID/payload, valid CRC-8 & CRC-16
                let length = rng.nextInt(in: 13...80)
                var bytes = (0..<length).map { _ in rng.nextByte() }
                bytes[0] = 0x55
                bytes[1] = UInt8(length & 0xFF)
                bytes[2] = UInt8(0x04 | ((length >> 8) & 0x03))
                bytes[3] = DUMLCRC.crc8(bytes[0..<3])
                let crc16 = DUMLCRC.crc16(bytes[0..<(length - 2)])
                bytes[length - 2] = UInt8(crc16 & 0xFF)
                bytes[length - 1] = UInt8((crc16 >> 8) & 0xFF)
                input = Data(bytes)

            default:
                // Valid telemetry frame wrapped inside a non-zero-startIndex Data slice
                let seq = UInt16(truncatingIfNeeded: rng.next())
                let flags = rng.nextByte()
                let valid = DJIMicProtocolUnitTests.makeValidTelemetryData(sequence: seq, flags: flags)
                let prefixCount = rng.nextInt(in: 1...9)
                var padded = Data((0..<prefixCount).map { _ in rng.nextByte() })
                padded.append(valid)
                input = padded.dropFirst(prefixCount)
            }

            // Exercise full parser pipeline; verify invariants whenever a frame succeeds.
            if let frame = try? DUMLFrame(data: input) {
                let raw = Array(frame.rawData)
                XCTAssertEqual(raw.count, frame.declaredLength)
                XCTAssertEqual(raw[0], 0x55)
                XCTAssertEqual(DUMLCRC.crc8(raw[0..<3]), frame.headerCRC)
                XCTAssertEqual(DUMLCRC.crc16(raw[0..<(raw.count - 2)]), frame.frameCRC)

                _ = DJIMicDeviceInfo(frame: frame)

                if let telemetry = try? DJIMicTelemetry(frame: frame) {
                    XCTAssertEqual(frame.commandSet, 0x5B)
                    XCTAssertEqual(frame.commandID, 0x03)
                    XCTAssertEqual(telemetry.isRecording, (telemetry.flags & 0x10) != 0)
                    _ = detector.process(telemetry)
                }
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "300 fuzz iterations must complete in bounded linear time (took \(elapsed)s)")
    }

    func testCaptureParserHandlesMalformedLinesWithoutCrashing() {
        let adversarialLog = """
        1796986210.140 Notification handle = 0xZZZZ value: 55 30
        1796986210.150 Notification handle = 0x8005 value: 55 GG 04
        1796986210.160 Notification handle = 0x8005 value: 5
        1796986210.170 Notification handle = 0x8005 value:
        Notification handle = 0x8005 value: 55 0e 04 66 3a 02 7a a2 00 5b 04 05 af 27
        1796986210.180 \u{1b}[0;94m[0C:9A:E6:F8:A7:7E]\u{1b}[0m[LE]> \r\rNotification handle = 0x8005 value: 55 0e 04 66 3a 02 7a a2 00 5b 04 05 af 27
        """

        let packets = DJIMicCaptureParser.parse(log: adversarialLog)
        XCTAssertEqual(packets.count, 2)
        XCTAssertNil(packets[0].timestamp)
        XCTAssertEqual(packets[0].data.count, 14)
        XCTAssertEqual(packets[1].timestamp ?? 0, 1796986210.180, accuracy: 0.0001)
        XCTAssertEqual(packets[1].data.count, 14)
    }
}
