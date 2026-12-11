import DJIMicKit
import DJIMicProtocol
import Foundation
import XCTest

final class CaptureReplayTests: XCTestCase {
    private func loadCaptureLog() throws -> String {
        let candidates: [URL?] = [
            Bundle.module.url(forResource: "dji-mic3-ble-capture-20261211", withExtension: "log"),
            Bundle.module.url(
                forResource: "dji-mic3-ble-capture-20261211",
                withExtension: "log",
                subdirectory: "Fixtures"
            ),
        ]
        guard let url = candidates.compactMap({ $0 }).first else {
            XCTFail("Missing bundled capture fixture dji-mic3-ble-capture-20261211.log")
            throw CocoaError(.fileNoSuchFile)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testReplayAll160RealDJIMic3Packets() throws {
        let log = try loadCaptureLog()
        let packets = DJIMicCaptureParser.parse(log: log)

        XCTAssertEqual(packets.count, 160, "Real capture must contain exactly 160 GATT notifications")
        XCTAssertTrue(packets.allSatisfy { $0.handle == 0x8005 })

        let t0 = try XCTUnwrap(packets.first?.timestamp)
        var detector = DJIMicButtonDetector()

        var crc8ValidCount = 0
        var completeFrameCount = 0
        var truncatedCount = 0
        var telemetryCount = 0
        var deviceInfoCount = 0
        var heartbeatCount = 0

        var baselineEvents: [(line: Int, sequence: UInt16, isRecording: Bool)] = []
        var toggleEvents: [(line: Int, dt: Double, sequence: UInt16, isRecording: Bool)] = []
        var unchangedCount = 0

        for (index, packet) in packets.enumerated() {
            let bytes = Array(packet.data)
            XCTAssertGreaterThanOrEqual(bytes.count, 4)
            XCTAssertEqual(bytes[0], DUMLFrame.sofByte)

            // Every single one of the 160 packets (including the 20-byte truncated one) has a valid CRC-8 header.
            XCTAssertEqual(
                DUMLCRC.crc8(bytes[0..<3]),
                bytes[3],
                "Header CRC-8 failed at packet index \(index), line \(packet.lineNumber)"
            )
            crc8ValidCount += 1

            do {
                let frame = try DUMLFrame(data: packet.data)
                completeFrameCount += 1

                if frame.commandSet == 0x5B && frame.commandID == 0x04 {
                    heartbeatCount += 1
                    XCTAssertEqual(frame.declaredLength, 14)
                    XCTAssertThrowsError(try DJIMicTelemetry(frame: frame)) { error in
                        XCTAssertEqual(
                            error as? DJIMicParseError,
                            .notTelemetryFrame(cmdSet: 0x5B, cmdID: 0x04, subType: nil)
                        )
                    }
                    continue
                }

                if let info = DJIMicDeviceInfo(frame: frame) {
                    deviceInfoCount += 1
                    XCTAssertEqual(frame.declaredLength, 52)
                    XCTAssertEqual(info.serialNumber, "9SFXNB6024Y84X")
                    XCTAssertEqual(info.shortDeviceID, "f8a77d")
                    XCTAssertThrowsError(try DJIMicTelemetry(frame: frame)) { error in
                        XCTAssertEqual(
                            error as? DJIMicParseError,
                            .notTelemetryFrame(cmdSet: 0x5B, cmdID: 0x03, subType: 0x01)
                        )
                    }
                    continue
                }

                let telemetry = try DJIMicTelemetry(frame: frame)
                telemetryCount += 1
                XCTAssertEqual(frame.declaredLength, DJIMicTelemetry.expectedFrameLength)

                let transition = detector.process(telemetry)
                switch transition {
                case .baseline(let isRecording):
                    baselineEvents.append((packet.lineNumber, telemetry.sequence, isRecording))
                case .toggled(let isRecording):
                    let dt = (packet.timestamp ?? t0) - t0
                    toggleEvents.append((packet.lineNumber, dt, telemetry.sequence, isRecording))
                case .unchanged:
                    unchangedCount += 1
                }
            } catch let error as DJIMicParseError {
                guard case .truncatedFrame(let expected, let actual) = error else {
                    XCTFail("Unexpected parse error \(error) at packet index \(index), line \(packet.lineNumber)")
                    return
                }
                truncatedCount += 1
                XCTAssertEqual(index, 0, "Only packet 0 (pre-MTU exchange) should be truncated")
                XCTAssertEqual(expected, 48)
                XCTAssertEqual(actual, 20)
                // Feeding the truncated packet directly into processNotification must not corrupt detector baseline.
                XCTAssertThrowsError(try detector.processNotification(packet.data)) { err in
                    XCTAssertEqual(err as? DJIMicParseError, .truncatedFrame(expected: 48, actual: 20))
                }
                XCTAssertNil(detector.lastRecordingState)
                XCTAssertNil(detector.lastSequence)
            }
        }

        XCTAssertEqual(crc8ValidCount, 160)
        XCTAssertEqual(completeFrameCount, 159)
        XCTAssertEqual(truncatedCount, 1)
        XCTAssertEqual(telemetryCount, 45)
        XCTAssertEqual(deviceInfoCount, 23)
        XCTAssertEqual(heartbeatCount, 91)
        XCTAssertEqual(telemetryCount + deviceInfoCount + heartbeatCount + truncatedCount, 160)

        // Baseline established on first complete telemetry frame without firing a toggle.
        XCTAssertEqual(baselineEvents.count, 1)
        XCTAssertEqual(baselineEvents[0].line, 39)
        XCTAssertEqual(baselineEvents[0].sequence, 0xA59D)
        XCTAssertFalse(baselineEvents[0].isRecording)

        // Exactly one button toggle across the entire capture: 0x01 -> 0x11 at line 83 (t = 13.254s).
        XCTAssertEqual(toggleEvents.count, 1)
        XCTAssertEqual(toggleEvents[0].line, 83)
        XCTAssertEqual(toggleEvents[0].sequence, 0xD572)
        XCTAssertTrue(toggleEvents[0].isRecording)
        XCTAssertEqual(toggleEvents[0].dt, 13.254, accuracy: 0.01)

        // 45 telemetry frames = 1 baseline + 1 toggle + 43 unchanged.
        XCTAssertEqual(unchangedCount, 43)
        XCTAssertEqual(detector.lastRecordingState, true)
    }
}
