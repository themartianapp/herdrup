@testable import DJIMicKit
import DJIMicProtocol
import Foundation
import XCTest

final class DJIMicProtocolUnitTests: XCTestCase {
    /// Builds a valid 48-byte DJI Mic 3 telemetry frame with exact DUML CRC-8 and CRC-16.
    static func makeValidTelemetryData(sequence: UInt16, flags: UInt8) -> Data {
        var bytes: [UInt8] = [
            0x55, 0x30, 0x04, 0x00,
            0x3A, 0x02,
            UInt8(sequence & 0xFF), UInt8((sequence >> 8) & 0xFF),
            0x00, 0x5B, 0x03,
            0x03, 0x20, 0x00, 0x02, 0x00,
            0x00, 0x00, 0x00, 0x1A, 0x90, 0x29, 0x04, flags,
            0x00, 0x78, 0x00, 0x00, 0x3D, 0x02, 0x3C, 0x02,
            0xE0, 0x00, 0x19, 0x01, 0x01, 0x00, 0x00, 0x00,
            0x00, 0x03, 0x00, 0x03, 0x00, 0x00,
            0x00, 0x00,
        ]
        bytes[3] = DUMLCRC.crc8(bytes[0..<3])
        let crc16 = DUMLCRC.crc16(bytes[0..<46])
        bytes[46] = UInt8(crc16 & 0xFF)
        bytes[47] = UInt8((crc16 >> 8) & 0xFF)
        return Data(bytes)
    }

    // MARK: - Detector Tests

    func testButtonDetectorZeroToOneAndOneToZeroTransitions() {
        var detector = DJIMicButtonDetector()

        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 100, isRecording: false)),
            .baseline(isRecording: false)
        )
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 200, isRecording: false)),
            .unchanged(isRecording: false)
        )
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 300, isRecording: true)),
            .toggled(isRecording: true)
        )
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 400, isRecording: true)),
            .unchanged(isRecording: true)
        )
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 500, isRecording: false)),
            .toggled(isRecording: false)
        )
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 600, isRecording: true)),
            .toggled(isRecording: true)
        )
    }

    func testButtonDetectorReconnectBaselineResetWhileAlreadyRecordingDoesNotFire() {
        var detector = DJIMicButtonDetector()

        // First session: idle -> recording
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 1, isRecording: false)),
            .baseline(isRecording: false)
        )
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 2, isRecording: true)),
            .toggled(isRecording: true)
        )

        // Simulate disconnect
        detector.reset()
        XCTAssertNil(detector.lastRecordingState)
        XCTAssertNil(detector.lastSequence)

        // Reconnect while mic is ALREADY recording: must establish baseline without firing toggle!
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 50, isRecording: true)),
            .baseline(isRecording: true)
        )
        // Subsequent steady frame stays unchanged
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 51, isRecording: true)),
            .unchanged(isRecording: true)
        )
        // Pressing button stops recording: emits 1 -> 0 toggle
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 52, isRecording: false)),
            .toggled(isRecording: false)
        )

        // Reset again and reconnect while idle: also establishes baseline without firing
        detector.reset()
        XCTAssertEqual(
            detector.process(DJIMicTelemetry(sequence: 90, isRecording: false)),
            .baseline(isRecording: false)
        )
    }

    func testButtonDetectorDuplicateSequenceGuard() {
        var guarded = DJIMicButtonDetector(ignoreDuplicateSequence: true)
        XCTAssertEqual(guarded.process(DJIMicTelemetry(sequence: 42, isRecording: false)), .baseline(isRecording: false))
        // Duplicate sequence with flipped state is suppressed
        XCTAssertEqual(guarded.process(DJIMicTelemetry(sequence: 42, isRecording: true)), .unchanged(isRecording: false))
        XCTAssertEqual(guarded.lastRecordingState, false)
        // New sequence toggles normally
        XCTAssertEqual(guarded.process(DJIMicTelemetry(sequence: 43, isRecording: true)), .toggled(isRecording: true))

        var unguarded = DJIMicButtonDetector(ignoreDuplicateSequence: false)
        XCTAssertEqual(unguarded.process(DJIMicTelemetry(sequence: 42, isRecording: false)), .baseline(isRecording: false))
        XCTAssertEqual(unguarded.process(DJIMicTelemetry(sequence: 42, isRecording: true)), .toggled(isRecording: true))
    }

    func testButtonDetectorProcessNotificationPreservesStateOnErrors() throws {
        var detector = DJIMicButtonDetector()
        let idle = Self.makeValidTelemetryData(sequence: 10, flags: 0x01)
        XCTAssertEqual(try detector.processNotification(idle), .baseline(isRecording: false))

        // Truncated packet throws and leaves state intact
        let truncated = idle.prefix(20)
        XCTAssertThrowsError(try detector.processNotification(truncated)) { error in
            XCTAssertEqual(error as? DJIMicParseError, .truncatedFrame(expected: 48, actual: 20))
        }
        XCTAssertEqual(detector.lastRecordingState, false)
        XCTAssertEqual(detector.lastSequence, 10)

        // Corrupted CRC-16 packet throws and leaves state intact
        var badCRC = Self.makeValidTelemetryData(sequence: 11, flags: 0x11)
        badCRC[47] ^= 0x01
        XCTAssertThrowsError(try detector.processNotification(badCRC)) { error in
            if case .invalidFrameCRC = error as? DJIMicParseError {
                // expected
            } else {
                XCTFail("Expected invalidFrameCRC, got \(error)")
            }
        }
        XCTAssertEqual(detector.lastRecordingState, false)
        XCTAssertEqual(detector.lastSequence, 10)

        // Valid recording packet still triggers cleanly
        let recording = Self.makeValidTelemetryData(sequence: 12, flags: 0x11)
        XCTAssertEqual(try detector.processNotification(recording), .toggled(isRecording: true))
    }

    // MARK: - Parser & CRC Validation Tests

    func testParserRejectsTooShortForHeader() {
        for length in 0..<4 {
            let data = Data(repeating: 0x55, count: length)
            XCTAssertThrowsError(try DUMLFrame(data: data)) { error in
                XCTAssertEqual(error as? DJIMicParseError, .tooShortForHeader(actual: length))
            }
        }
    }

    func testParserRejectsInvalidSOF() {
        var data = Self.makeValidTelemetryData(sequence: 1, flags: 0x01)
        data[0] = 0xAA
        XCTAssertThrowsError(try DUMLFrame(data: data)) { error in
            XCTAssertEqual(error as? DJIMicParseError, .invalidSOF(0xAA))
        }
    }

    func testParserRejectsCorruptedHeaderCRC8() {
        var data = Self.makeValidTelemetryData(sequence: 1, flags: 0x01)
        let originalCRC = data[3]
        data[3] ^= 0x80
        XCTAssertThrowsError(try DUMLFrame(data: data)) { error in
            XCTAssertEqual(
                error as? DJIMicParseError,
                .invalidHeaderCRC(expected: originalCRC, actual: originalCRC ^ 0x80)
            )
        }
    }

    func testParserRejectsCorruptedFrameCRC16() {
        var data = Self.makeValidTelemetryData(sequence: 1, flags: 0x01)
        let expectedCRC = UInt16(data[46]) | (UInt16(data[47]) << 8)
        data[23] ^= 0x10 // mutate recording flag without updating CRC-16
        let mutatedExpected = DUMLCRC.crc16(data.prefix(46))
        XCTAssertThrowsError(try DUMLFrame(data: data)) { error in
            XCTAssertEqual(
                error as? DJIMicParseError,
                .invalidFrameCRC(expected: mutatedExpected, actual: expectedCRC)
            )
        }
    }

    func testParserRejectsInvalidDeclaredLength() {
        var header: [UInt8] = [0x55, 0x0C, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
        header[3] = DUMLCRC.crc8(header[0..<3])
        XCTAssertThrowsError(try DUMLFrame(data: Data(header))) { error in
            XCTAssertEqual(error as? DJIMicParseError, .invalidDeclaredLength(12))
        }
    }

    func testParserHandlesNonZeroDataSliceStartIndex() throws {
        let valid = Self.makeValidTelemetryData(sequence: 0x1234, flags: 0x11)
        var padded = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00])
        padded.append(valid)
        let slice = padded.dropFirst(5)
        XCTAssertEqual(slice.startIndex, 5)

        let telemetry = try DJIMicTelemetry(data: slice)
        XCTAssertEqual(telemetry.sequence, 0x1234)
        XCTAssertTrue(telemetry.isRecording)
        XCTAssertEqual(telemetry.flags, 0x11)
    }

    func testNonTelemetryDUMLFramesIgnoredCleanly() throws {
        // Real 52-byte device-info frame from capture (line 28)
        let devInfoHex = "55 34 04 ac 3a 02 12 a2 00 5b 03 03 24 00 01 00 00 00 00 12 01 06 00 02 39 53 46 58 4e 42 36 30 32 34 59 38 34 58 04 00 00 00 00 06 66 38 61 37 37 64 d2 c5"
        let devInfoData = Data(devInfoHex.split(separator: " ").compactMap { UInt8($0, radix: 16) })
        let devFrame = try DUMLFrame(data: devInfoData)
        let info = try XCTUnwrap(DJIMicDeviceInfo(frame: devFrame))
        XCTAssertEqual(info.serialNumber, "9SFXNB6024Y84X")
        XCTAssertEqual(info.shortDeviceID, "f8a77d")
        XCTAssertThrowsError(try DJIMicTelemetry(frame: devFrame)) { error in
            XCTAssertEqual(error as? DJIMicParseError, .notTelemetryFrame(cmdSet: 0x5B, cmdID: 0x03, subType: 0x01))
        }

        // Real 14-byte short heartbeat frame from capture (line 32)
        let shortHex = "55 0e 04 66 3a 02 7a a2 00 5b 04 05 af 27"
        let shortData = Data(shortHex.split(separator: " ").compactMap { UInt8($0, radix: 16) })
        let shortFrame = try DUMLFrame(data: shortData)
        XCTAssertNil(DJIMicDeviceInfo(frame: shortFrame))
        XCTAssertThrowsError(try DJIMicTelemetry(frame: shortFrame)) { error in
            XCTAssertEqual(error as? DJIMicParseError, .notTelemetryFrame(cmdSet: 0x5B, cmdID: 0x04, subType: nil))
        }
    }

    // MARK: - Advertising Matcher Tests

    func testAdvertisingMatcher() {
        let djiMfrData = Data([0xAA, 0x08, 0x01, 0x02])
        let appleMfrData = Data([0x4C, 0x00, 0x10, 0x05])

        // Exact DJI Mic 3 name match (with or without service/mfr)
        XCTAssertTrue(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: "DJI Mic 3 TX-f8a77d",
                serviceUUIDs: [],
                manufacturerData: nil
            )
        )
        XCTAssertTrue(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: "dji mic 2 tx-123456",
                serviceUUIDs: ["FFF0"],
                manufacturerData: djiMfrData
            )
        )

        // Service 0xFFF0 + DJI manufacturer ID 0x08AA match (even without name)
        XCTAssertTrue(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: nil,
                serviceUUIDs: ["FFF0"],
                manufacturerData: djiMfrData
            )
        )
        XCTAssertTrue(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: nil,
                serviceUUIDs: ["0000fff0-0000-1000-8000-00805f9b34fb"],
                manufacturerData: djiMfrData
            )
        )

        // Unrelated devices MUST be rejected
        XCTAssertFalse(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: "Generic BLE Lamp",
                serviceUUIDs: ["FFF0"],
                manufacturerData: nil
            )
        )
        XCTAssertFalse(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: "DJI Mini 4 Pro",
                serviceUUIDs: ["180A"],
                manufacturerData: djiMfrData
            )
        )
        XCTAssertFalse(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: "AirPods Pro",
                serviceUUIDs: ["180F"],
                manufacturerData: appleMfrData
            )
        )
        XCTAssertFalse(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: nil,
                serviceUUIDs: [],
                manufacturerData: nil
            )
        )
        XCTAssertFalse(
            DJIMicUUIDs.isDJIMicAdvertising(
                name: nil,
                serviceUUIDs: ["FFF0"],
                manufacturerData: Data([0xAA]) // truncated 1-byte manufacturer payload
            )
        )
        XCTAssertEqual(DJIMicUUIDs.manufacturerCompanyID(from: djiMfrData), 0x08AA)
        XCTAssertNil(DJIMicUUIDs.manufacturerCompanyID(from: Data([0xAA])))
    }

    // MARK: - Zero-Copy DUMLPacket Classifier Tests

    func testDUMLPacketClassifiesTelemetryDeviceInfoHeartbeatAndErrorsWithoutThrowing() throws {
        // Telemetry frame (including non-zero Data slice startIndex)
        let telemetryRaw = Self.makeValidTelemetryData(sequence: 0x2233, flags: 0x11)
        var padded = Data([0xAA, 0xBB, 0xCC])
        padded.append(telemetryRaw)
        let slice = padded.dropFirst(3)
        switch DUMLPacket.parse(slice) {
        case .success(.telemetry(let telemetry)):
            XCTAssertEqual(telemetry.sequence, 0x2233)
            XCTAssertTrue(telemetry.isRecording)
            XCTAssertEqual(telemetry.flags, 0x11)
            XCTAssertEqual(telemetry.rawData.count, 48)
        default:
            XCTFail("Expected .success(.telemetry)")
        }

        // Device info frame
        let devInfoHex = "55 34 04 ac 3a 02 12 a2 00 5b 03 03 24 00 01 00 00 00 00 12 01 06 00 02 39 53 46 58 4e 42 36 30 32 34 59 38 34 58 04 00 00 00 00 06 66 38 61 37 37 64 d2 c5"
        let devInfoData = Data(devInfoHex.split(separator: " ").compactMap { UInt8($0, radix: 16) })
        switch DUMLPacket.parse(devInfoData) {
        case .success(.deviceInfo(let info)):
            XCTAssertEqual(info.serialNumber, "9SFXNB6024Y84X")
            XCTAssertEqual(info.shortDeviceID, "f8a77d")
        default:
            XCTFail("Expected .success(.deviceInfo)")
        }

        // Short 14-byte heartbeat classifies cleanly as .other without throwing
        let shortHex = "55 0e 04 66 3a 02 7a a2 00 5b 04 05 af 27"
        let shortData = Data(shortHex.split(separator: " ").compactMap { UInt8($0, radix: 16) })
        switch DUMLPacket.parse(shortData) {
        case .success(.other(let frame)):
            XCTAssertEqual(frame.commandSet, 0x5B)
            XCTAssertEqual(frame.commandID, 0x04)
            XCTAssertEqual(Array(frame.payload), [0x05])
            XCTAssertEqual(frame.rawData, shortData)
        default:
            XCTFail("Expected .success(.other) for heartbeat")
        }

        // Truncated packet returns .failure(.truncatedFrame)
        XCTAssertEqual(
            DUMLPacket.parse(telemetryRaw.prefix(20)),
            .failure(.truncatedFrame(expected: 48, actual: 20))
        )
    }

    /// Regression for P2 [6]: a CRC-valid 38-byte device-info frame has `bodyEnd = 36`, so bytes
    /// `36..<38` are the trailing CRC-16 — even when both CRC bytes are printable ASCII (`0x20...0x7E`),
    /// `DJIMicDeviceInfo` must NEVER read them into `serialNumber`.
    func testShort38ByteDeviceInfoFrameWithPrintableCRCBytesNeverLeaksCRCIntoSerialNumber() throws {
        func makeDeviceInfoFrame(length: Int, sequence: UInt16, serialBytes: [UInt8]) -> Data {
            precondition(length >= 17)
            var frame = [UInt8](repeating: 0x00, count: length)
            frame[0] = 0x55
            frame[1] = UInt8(length & 0xFF)
            frame[2] = UInt8(((length >> 8) & 0x03) | (1 << 2))
            frame[3] = DUMLCRC.crc8(frame[0..<3])
            frame[4] = 0x3A
            frame[5] = 0x02
            frame[6] = UInt8(sequence & 0xFF)
            frame[7] = UInt8(sequence >> 8)
            frame[8] = 0x00
            frame[9] = DJIMicTelemetry.commandSet
            frame[10] = DJIMicTelemetry.commandID
            frame[14] = DJIMicDeviceInfo.deviceInfoSubType
            for (offset, byte) in serialBytes.enumerated() where 24 + offset < length - 2 {
                frame[24 + offset] = byte
            }
            let crc = DUMLCRC.crc16(frame[0..<(length - 2)])
            frame[length - 2] = UInt8(crc & 0xFF)
            frame[length - 1] = UInt8(crc >> 8)
            return Data(frame)
        }

        // Find a sequence whose 38-byte device-info frame has two printable ASCII CRC-16 bytes.
        let partialSerial = Array("9SFXNB6024Y8".utf8)
        XCTAssertEqual(partialSerial.count, 12)
        var shortFrameWithPrintableCRC: Data?
        for seq: UInt16 in 0..<10_000 {
            let candidate = makeDeviceInfoFrame(length: 38, sequence: seq, serialBytes: partialSerial)
            let crcLo = candidate[36]
            let crcHi = candidate[37]
            if (0x20...0x7E).contains(crcLo) && (0x20...0x7E).contains(crcHi) {
                shortFrameWithPrintableCRC = candidate
                break
            }
        }
        let shortData = try XCTUnwrap(shortFrameWithPrintableCRC, "Must construct a 38-byte frame with printable CRC bytes")
        XCTAssertEqual(shortData.count, 38)
        XCTAssertTrue((0x20...0x7E).contains(shortData[36]))
        XCTAssertTrue((0x20...0x7E).contains(shortData[37]))

        switch DUMLPacket.parse(shortData) {
        case .success(.deviceInfo(let info)):
            XCTAssertNil(info.serialNumber, "38-byte frame (bodyEnd=36) must not leak trailing CRC bytes into serialNumber")
            XCTAssertNil(info.shortDeviceID)
        default:
            XCTFail("Expected .success(.deviceInfo) for 38-byte device-info frame")
        }

        // A 40-byte device-info frame (`bodyEnd = 38`) fits all 14 fixed-width serial bytes cleanly.
        let fullSerial = Array("9SFXNB6024Y84X".utf8)
        let exactSerialData = makeDeviceInfoFrame(length: 40, sequence: 42, serialBytes: fullSerial)
        switch DUMLPacket.parse(exactSerialData) {
        case .success(.deviceInfo(let info)):
            XCTAssertEqual(info.serialNumber, "9SFXNB6024Y84X")
            XCTAssertNil(info.shortDeviceID)
        default:
            XCTFail("Expected .success(.deviceInfo) for 40-byte device-info frame")
        }

        // Single-dispatch classifier also safely classifies a short subType=0x02 frame (too short for flags) as .other.
        var shortTelemetry = [UInt8](repeating: 0x00, count: 20)
        shortTelemetry[0] = 0x55
        shortTelemetry[1] = 20
        shortTelemetry[2] = 0x04
        shortTelemetry[3] = DUMLCRC.crc8(shortTelemetry[0..<3])
        shortTelemetry[9] = DJIMicTelemetry.commandSet
        shortTelemetry[10] = DJIMicTelemetry.commandID
        shortTelemetry[14] = DJIMicTelemetry.telemetrySubType
        let stCRC = DUMLCRC.crc16(shortTelemetry[0..<18])
        shortTelemetry[18] = UInt8(stCRC & 0xFF)
        shortTelemetry[19] = UInt8(stCRC >> 8)
        switch DUMLPacket.parse(Data(shortTelemetry)) {
        case .success(.other(let frame)):
            XCTAssertEqual(frame.subType, DJIMicTelemetry.telemetrySubType)
        default:
            XCTFail("Short frame with subType=0x02 and bodyEnd <= flagsPacketOffset must classify as .other")
        }
    }

    // MARK: - Scan vs Reconnect Coordinator Tests

    func testManualScanDuringReconnectCanBeStoppedAndResumesAutoReconnect() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        var state = DJIMicScanReconnectState()

        // Connect and subscribe, then lose BLE link -> .reconnecting(saved).
        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: true, bluetoothAvailability: .poweredOn)
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)
        XCTAssertEqual(state.connectionState, .connected(saved))
        XCTAssertFalse(state.isScanningForDevices)

        let disconnectEffect = state.handleDisconnectOrFailure(peripheralID: saved.id, autoReconnect: true)
        XCTAssertEqual(disconnectEffect, .scheduleReconnect(saved))
        XCTAssertEqual(state.connectionState, .reconnecting(saved))
        XCTAssertEqual(state.reconnectTarget, saved)
        XCTAssertFalse(state.isScanningForDevices)

        // Start manual discovery scan while reconnecting: MUST set isScanningForDevices == true
        // WITHOUT erasing reconnectTarget or cancelling active reconnect retries!
        let startEffect = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertEqual(startEffect, .startBLEScan)
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.reconnectTarget, saved)
        XCTAssertEqual(state.connectionState, .reconnecting(saved))

        // Stop manual discovery scan: MUST clear isScanningForDevices and resume auto-reconnect!
        let stopEffect = state.stopUserScan(bluetoothPoweredOn: true, autoReconnect: true)
        XCTAssertEqual(stopEffect, .stopBLEScanAndResumeReconnect(saved))
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertEqual(state.reconnectTarget, saved)
        XCTAssertEqual(state.connectionState, .reconnecting(saved))

        // Second stop is a clean no-op.
        XCTAssertEqual(state.stopUserScan(bluetoothPoweredOn: true, autoReconnect: true), .noOp)
    }

    /// Regression for P1 [3]: disconnecting or failing to connect while manual discovery is active
    /// must STILL schedule reconnect backoff and retry direct `retrievePeripherals` + `connect`
    /// without waiting on a second coalesced `didDiscover` or stopping manual discovery.
    func testDisconnectDuringManualDiscoverySchedulesIndependentDirectReconnect() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        var state = DJIMicScanReconnectState()

        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: true, bluetoothAvailability: .poweredOn)
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)

        // User opens Settings and starts manual discovery while already connected.
        XCTAssertEqual(state.startUserScan(bluetoothAvailability: .poweredOn), .startBLEScan)
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .connected(saved))

        // Unexpected disconnect during active manual discovery MUST still schedule reconnect timer
        // and keep `isScanningForDevices == true`.
        let disconnectEffect = state.handleDisconnectOrFailure(peripheralID: saved.id, autoReconnect: true)
        XCTAssertEqual(disconnectEffect, .scheduleReconnect(saved))
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .reconnecting(saved))
        XCTAssertEqual(state.reconnectTarget, saved)

        // Reconnect timer fires while manual discovery is STILL open (even on alternating attempts):
        // must attempt direct connect via `retrievePeripherals` + `connect` without needing `didDiscover`.
        XCTAssertEqual(
            state.handleReconnectTimerFired(for: saved.id, autoReconnect: true, preferScanFallback: false),
            .attemptDirectConnect(saved)
        )
        XCTAssertEqual(
            state.handleReconnectTimerFired(for: saved.id, autoReconnect: true, preferScanFallback: true),
            .attemptDirectConnect(saved)
        )

        // Direct reconnect attempt MUST NOT stop the user's manual discovery scan!
        let reconnectEffect = state.beginConnect(
            to: saved,
            isReconnect: true,
            peripheralCached: true,
            bluetoothAvailability: .poweredOn
        )
        XCTAssertEqual(reconnectEffect, .connectDirect(stopBLEScan: false))
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertTrue(state.hasActiveConnectionAttempt)
        XCTAssertEqual(state.connectionState, .reconnecting(saved))

        // If that retry fails while manual discovery is still active, it schedules the next retry too.
        XCTAssertEqual(
            state.handleDisconnectOrFailure(peripheralID: saved.id, autoReconnect: true),
            .scheduleReconnect(saved)
        )
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .reconnecting(saved))

        // Once the next direct retry succeeds, user still controls manual discovery until Stop Scanning.
        _ = state.beginConnect(to: saved, isReconnect: true, peripheralCached: true, bluetoothAvailability: .poweredOn)
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)
        XCTAssertEqual(state.connectionState, .connected(saved))
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.stopUserScan(bluetoothPoweredOn: true, autoReconnect: true), .stopBLEScan)
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .connected(saved))
    }

    func testManualScanWhileReconnectingAllowsDiscoveringSavedDeviceAndSwitchingToAnother() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        let other = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-a1c902")
        var state = DJIMicScanReconnectState()

        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: false, bluetoothAvailability: .poweredOn)
        XCTAssertTrue(state.isReconnectScanActive)
        XCTAssertFalse(state.isScanningForDevices)

        // User starts manual discovery while waiting for saved device.
        let scanEffect = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertEqual(scanEffect, .startBLEScan)
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.reconnectTarget, saved)

        // Unrelated DJI Mic advertises: stays scanning, does not auto-connect.
        XCTAssertEqual(state.handleDiscovered(other, autoReconnect: true), .none)
        XCTAssertTrue(state.isScanningForDevices)

        // Saved DJI Mic advertises during manual scan: reconnects without terminating user scan.
        let discoveredSaved = state.handleDiscovered(saved, autoReconnect: true)
        XCTAssertEqual(discoveredSaved, .connectPeripheral(stopBLEScan: false))
        XCTAssertTrue(state.isScanningForDevices)

        // User finishes subscribing, then stops scanning -> stays connected!
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)
        XCTAssertEqual(state.connectionState, .connected(saved))
        XCTAssertTrue(state.isScanningForDevices)

        let stopWhileConnected = state.stopUserScan(bluetoothPoweredOn: true, autoReconnect: true)
        XCTAssertEqual(stopWhileConnected, .stopBLEScan)
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .connected(saved))

        // User scans again while connected, then picks `other` -> stops discovery and switches target.
        _ = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .connected(saved))

        let switchEffect = state.beginConnect(to: other, isReconnect: false, peripheralCached: true, bluetoothAvailability: .poweredOn)
        XCTAssertEqual(switchEffect, .connectDirect(stopBLEScan: true))
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertNil(state.connectedDevice)
        XCTAssertEqual(state.reconnectTarget, other)
        XCTAssertEqual(state.connectionState, .connecting(other))
    }

    /// Regression for P2 [5]: CoreBluetooth `.resetting` must be distinguished from initial `.unknown` —
    /// retiring the active connection, requesting full peripheral cache reset, transitioning out of
    /// `.connected` (so callers dispatch `hardwareLinkLost`), and preserving `reconnectTarget` for `.poweredOn`.
    func testBluetoothResettingRetiresConnectionClearsCacheAndPreservesReconnectTarget() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        var state = DJIMicScanReconnectState()

        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: true, bluetoothAvailability: .poweredOn)
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)
        _ = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertTrue(state.connectionState.isConnected)
        XCTAssertTrue(state.isScanningForDevices)

        // Initial/spurious `.unknown` does not tear down an active session.
        XCTAssertEqual(state.bluetoothStateChanged(to: .unknown, autoReconnect: true), .none)
        XCTAssertTrue(state.connectionState.isConnected)
        XCTAssertEqual(state.connectedDevice, saved)

        // `.resetting` MUST retire the connection, request cached-peripheral teardown,
        // transition out of `.connected`, and preserve `reconnectTarget`.
        let resetEffect = state.bluetoothStateChanged(to: .resetting, autoReconnect: true)
        XCTAssertEqual(resetEffect, .resetBluetoothSession)
        XCTAssertNil(state.connectedDevice)
        XCTAssertFalse(state.connectionState.isConnected)
        XCTAssertEqual(state.connectionState, .bluetoothUnavailable)
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertFalse(state.hasActiveConnectionAttempt)
        XCTAssertEqual(state.reconnectTarget, saved)

        // When `.poweredOn` returns, reconnect resumes against `saved` with fresh peripheral handles.
        let powerOnEffect = state.bluetoothStateChanged(to: .poweredOn, autoReconnect: true)
        XCTAssertEqual(powerOnEffect, .beginConnect(device: saved, isReconnect: true))
    }

    func testBluetoothPowerCycleClearsUserScanWhilePreservingReconnectTarget() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        var state = DJIMicScanReconnectState()

        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: true, bluetoothAvailability: .poweredOn)
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)
        _ = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertTrue(state.isScanningForDevices)

        let offEffect = state.bluetoothStateChanged(to: .poweredOff, autoReconnect: true)
        XCTAssertEqual(offEffect, .resetBluetoothSession)
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .poweredOff)
        XCTAssertEqual(state.reconnectTarget, saved)

        let onEffect = state.bluetoothStateChanged(to: .poweredOn, autoReconnect: true)
        XCTAssertEqual(onEffect, .beginConnect(device: saved, isReconnect: true))

        // Explicit disconnect forgets target and clears everything.
        state.disconnect(bluetoothAvailability: .poweredOn)
        XCTAssertNil(state.reconnectTarget)
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertEqual(state.connectionState, .idle)
    }

    /// Regression for Round 3 P2 [2]: with a saved transmitter, tapping "Scan for DJI Mic" while
    /// CoreBluetooth is still `.unknown` queues discovery; when `.poweredOn` arrives with a cached
    /// peripheral, replaying the pending saved-device connect MUST NOT clear `isScanningForDevices`
    /// or request `stopBLEScan: true`.
    func testSavedConnectQueuedBeforePoweredOnDoesNotCancelRequestedManualDiscoveryScan() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        let other = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-a1c902")
        var state = DJIMicScanReconnectState()

        // 1. Saved transmitter connect queued while Bluetooth is still `.unknown`.
        let queuedConnect = state.beginConnect(
            to: saved,
            isReconnect: false,
            peripheralCached: false,
            bluetoothAvailability: .unknown
        )
        XCTAssertEqual(queuedConnect, .waitForBluetoothPowerOn)
        XCTAssertTrue(state.hasPendingInitialConnect)
        XCTAssertFalse(state.isScanningForDevices)

        // 2. User taps "Scan for DJI Mic" while Bluetooth is still `.unknown`.
        let queuedScan = state.startUserScan(bluetoothAvailability: .unknown)
        XCTAssertEqual(queuedScan, .none)
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertTrue(state.hasPendingInitialConnect)
        XCTAssertEqual(state.reconnectTarget, saved)

        // 3. Bluetooth reaches `.poweredOn`: reducer requests BOTH discovery scan and pending connect.
        let powerOnEffect = state.bluetoothStateChanged(to: .poweredOn, autoReconnect: true)
        XCTAssertEqual(powerOnEffect, .startDiscoveryScanAndConnect(device: saved, isReconnect: false))
        XCTAssertTrue(state.isScanningForDevices)

        // 4. Replaying the pending saved-device connect with `preservesUserScan: true` and a cached
        //    peripheral MUST keep `isScanningForDevices == true` and return `stopBLEScan: false`!
        let replayEffect = state.beginConnect(
            to: saved,
            isReconnect: false,
            preservesUserScan: true,
            peripheralCached: true,
            bluetoothAvailability: .poweredOn
        )
        XCTAssertEqual(replayEffect, .connectDirect(stopBLEScan: false))
        XCTAssertTrue(state.isScanningForDevices, "Replaying pending saved connect on .poweredOn must not cancel manual discovery")
        XCTAssertTrue(state.hasActiveConnectionAttempt)
        XCTAssertEqual(state.connectionState, .connecting(saved))

        // 5. Explicit user selection of another transmitter STILL stops manual discovery.
        let explicitSelect = state.beginConnect(
            to: other,
            isReconnect: false,
            peripheralCached: true,
            bluetoothAvailability: .poweredOn
        )
        XCTAssertEqual(explicitSelect, .connectDirect(stopBLEScan: true))
        XCTAssertFalse(state.isScanningForDevices)
        XCTAssertEqual(state.reconnectTarget, other)
    }

    // MARK: - DJIMicMonitor End-to-End Transport Tests (Round 3 [2] & [3])

    func testMonitorEnableDoesNotScanAndExecutesTransportEffectsEndToEnd() async {
        await MainActor.run {
            let mic1 = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d", rssi: -48)
            let mic2 = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-a1c902", rssi: -64)
            let lampID = UUID()

            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [
                    DJIMicBLEAdvertisement(
                        id: lampID,
                        advertisedName: "Generic BLE Lamp",
                        serviceUUIDs: ["FFF0"],
                        rssi: -50
                    ),
                    DJIMicBLEAdvertisement(
                        id: mic1.id,
                        advertisedName: mic1.name,
                        peripheralName: mic1.name,
                        serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                        rssi: -48
                    ),
                    DJIMicBLEAdvertisement(
                        id: mic2.id,
                        advertisedName: mic2.name,
                        peripheralName: mic2.name,
                        serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                        rssi: -64
                    ),
                ],
                cachedIDs: [mic1.id, mic2.id]
            )

            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
            var toggles: [Bool] = []
            monitor.onButtonToggle = { toggles.append($0) }

            // Init must not activate Bluetooth.
            XCTAssertEqual(transport.activateCount, 0)

            // Enabling monitoring must NOT scan or emit discovered devices.
            monitor.setEnabled(true)
            XCTAssertEqual(transport.activateCount, 1)
            XCTAssertEqual(transport.startScanCount, 0)
            XCTAssertEqual(monitor.connectionState, .idle)
            XCTAssertFalse(monitor.isScanningForDevices)
            XCTAssertTrue(monitor.discoveredDevices.isEmpty)

            // Starting manual scan runs transport.startScan and filters advertisements through DJIMicMonitor.
            monitor.startScanning()
            XCTAssertEqual(transport.startScanCount, 1)
            XCTAssertTrue(monitor.isScanningForDevices)
            XCTAssertEqual(monitor.connectionState, .scanning)
            XCTAssertEqual(monitor.discoveredDevices, [mic1, mic2])
            XCTAssertFalse(transport.acceptedAdvertisementIDs.contains(lampID))

            // Selecting mic1 stops scanning and executes transport.connect -> didConnect -> didSubscribe.
            let expectedConnectedMic1 = DJIMicDevice(id: mic1.id, name: mic1.name)
            monitor.connect(to: mic1)
            XCTAssertEqual(transport.stopScanCount, 1)
            XCTAssertEqual(transport.connectIDs, [mic1.id])
            XCTAssertFalse(monitor.isScanningForDevices)
            XCTAssertEqual(monitor.connectedDevice, expectedConnectedMic1)
            XCTAssertEqual(monitor.connectionState, .connected(expectedConnectedMic1))

            // Baseline telemetry establishes state without firing toggle; transitions emit edges.
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 1, flags: 0x01), from: mic1.id)
            XCTAssertEqual(toggles, [])
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 2, flags: 0x11), from: mic1.id)
            XCTAssertEqual(toggles, [true])
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 3, flags: 0x01), from: mic1.id)
            XCTAssertEqual(toggles, [true, false])

            // Unexpected disconnect resets detector baseline so reconnecting while recording does not false-trigger.
            transport.emitDisconnect(peripheralID: mic1.id)
            XCTAssertNil(monitor.connectedDevice)
            XCTAssertEqual(monitor.connectionState, .reconnecting(expectedConnectedMic1))

            monitor.connect(to: mic1)
            XCTAssertEqual(monitor.connectionState, .connected(expectedConnectedMic1))
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 4, flags: 0x11), from: mic1.id)
            XCTAssertEqual(toggles, [true, false], "Reconnect while mic is already recording must establish baseline only")
        }
    }

    func testMonitorQueuedSavedConnectAndManualScanBeforePoweredOnPreservesDiscoveryScan() async {
        await MainActor.run {
            let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d", rssi: -48)
            let other = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-a1c902", rssi: -64)

            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .unknown,
                advertisements: [
                    DJIMicBLEAdvertisement(
                        id: saved.id,
                        advertisedName: saved.name,
                        peripheralName: saved.name,
                        serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                        rssi: -48
                    ),
                    DJIMicBLEAdvertisement(
                        id: other.id,
                        advertisedName: other.name,
                        peripheralName: other.name,
                        serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                        rssi: -64
                    ),
                ],
                cachedIDs: [saved.id]
            )

            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)

            // Queue saved-device connect AND manual discovery while Bluetooth is still `.unknown`.
            monitor.connectSaved(uuid: saved.id, name: saved.name)
            monitor.startScanning()
            XCTAssertTrue(monitor.isScanningForDevices)
            XCTAssertEqual(transport.startScanCount, 0)
            XCTAssertEqual(transport.connectIDs, [])

            // Bluetooth powers on: monitor must connect directly to `saved` AND start discovery scan
            // WITHOUT cancelling the scan it just started!
            transport.setAvailability(.poweredOn)
            XCTAssertTrue(monitor.isScanningForDevices, "Manual discovery must stay active after .poweredOn replay")
            XCTAssertEqual(transport.startScanCount, 1)
            XCTAssertEqual(transport.stopScanCount, 0, "Replaying pending saved connect must not stop discovery scan")
            XCTAssertEqual(transport.connectIDs, [saved.id])
            XCTAssertEqual(monitor.connectedDevice?.id, saved.id)
            XCTAssertEqual(monitor.discoveredDevices.map(\.id), [saved.id, other.id])

            // Stopping discovery manually keeps the saved connection intact.
            monitor.stopScanning()
            XCTAssertFalse(monitor.isScanningForDevices)
            XCTAssertEqual(transport.stopScanCount, 1)
            XCTAssertEqual(monitor.connectedDevice?.id, saved.id)
            XCTAssertEqual(monitor.connectionState, .connected(DJIMicDevice(id: saved.id, name: saved.name)))
        }
    }

    /// Regression for #1245 (P2): `.poweredOff`, `.unauthorized`, and `.unsupported` must retire
    /// the local link WITHOUT issuing radio `cancelConnection` or `stopScan` commands, clear cached
    /// peripheral handles and discovered devices, reset the button detector, and preserve `reconnectTarget`.
    func testMonitorUnavailableBluetoothStatesRetireLinkWithoutRadioCancelAndClearCaches() async {
        await MainActor.run {
            let unavailableCases: [(DJIMicBluetoothAvailability, DJIMicConnectionState)] = [
                (.poweredOff, .poweredOff),
                (.unauthorized, .unauthorized),
                (.unsupported, .bluetoothUnavailable),
            ]

            for (unavailable, expectedState) in unavailableCases {
                let mic = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d", rssi: -48)
                let ad = DJIMicBLEAdvertisement(
                    id: mic.id,
                    advertisedName: mic.name,
                    peripheralName: mic.name,
                    serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                    rssi: -48
                )
                let transport = RecordingDJIMicBLETransport(
                    initialAvailability: .poweredOn,
                    advertisements: [ad],
                    cachedIDs: [mic.id]
                )
                let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
                var toggles: [Bool] = []
                monitor.onButtonToggle = { toggles.append($0) }

                // Connect, establish baseline, and start a manual scan so both link and discovery are active.
                monitor.connect(to: mic)
                XCTAssertEqual(monitor.connectedDevice?.id, mic.id)
                transport.emitNotification(Self.makeValidTelemetryData(sequence: 1, flags: 0x01), from: mic.id)
                monitor.startScanning()
                XCTAssertTrue(monitor.isScanningForDevices)
                XCTAssertFalse(monitor.discoveredDevices.isEmpty)

                let stopScanBefore = transport.stopScanCount
                let cancelBefore = transport.cancelConnectionIDs.count
                let resetBefore = transport.resetSessionCount

                // Transition to unavailable state: must NOT call cancelConnection or stopScan!
                transport.setAvailability(unavailable)
                XCTAssertEqual(
                    transport.cancelConnectionIDs.count,
                    cancelBefore,
                    "Unavailable state \(unavailable) must not issue radio cancelConnection"
                )
                XCTAssertEqual(
                    transport.stopScanCount,
                    stopScanBefore,
                    "Unavailable state \(unavailable) must not issue radio stopScan"
                )
                XCTAssertEqual(
                    transport.resetSessionCount,
                    resetBefore + 1,
                    "Unavailable state \(unavailable) must clear cached peripheral handles via resetSession"
                )
                XCTAssertFalse(transport.hasCachedPeripheral(id: mic.id))
                XCTAssertNil(monitor.connectedDevice)
                XCTAssertFalse(monitor.isScanningForDevices)
                XCTAssertTrue(monitor.discoveredDevices.isEmpty)
                XCTAssertEqual(monitor.connectionState, expectedState)

                // Powering back on must rediscover & reconnect the preserved target with fresh handles
                // and a reset button detector baseline (recording flag on reconnect must not false-toggle).
                transport.setAvailability(.poweredOn)
                XCTAssertEqual(monitor.connectedDevice?.id, mic.id)
                XCTAssertEqual(monitor.connectionState, .connected(DJIMicDevice(id: mic.id, name: mic.name)))
                transport.emitNotification(Self.makeValidTelemetryData(sequence: 2, flags: 0x11), from: mic.id)
                XCTAssertEqual(toggles, [], "Detector baseline must be reset across \(unavailable)")
            }
        }
    }

    /// Regression for #1246 (P2): reselecting the already-connected checked transmitter must be
    /// idempotent (keep `.connected(device)`, no `.connecting` transition, no redundant `connect`,
    /// no false link loss) while still stopping an active manual discovery scan.
    func testMonitorReselectingAlreadyConnectedTransmitterIsIdempotentAndStopsScan() async {
        await Task { @MainActor in
            let mic = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d", rssi: -48)
            let ad = DJIMicBLEAdvertisement(
                id: mic.id,
                advertisedName: mic.name,
                peripheralName: mic.name,
                serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                rssi: -48
            )
            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [ad],
                cachedIDs: [mic.id]
            )
            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
            var toggles: [Bool] = []
            monitor.onButtonToggle = { toggles.append($0) }

            monitor.connect(to: mic)
            let expectedConnected = DJIMicDevice(id: mic.id, name: mic.name)
            XCTAssertEqual(monitor.connectedDevice, expectedConnected)
            XCTAssertEqual(monitor.connectionState, .connected(expectedConnected))
            XCTAssertEqual(transport.connectIDs, [mic.id])

            // Establish button detector baseline (idle = 0x01).
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 1, flags: 0x01), from: mic.id)
            XCTAssertEqual(toggles, [])

            // Start scanning while connected, then subscribe to monitor events to catch any state churn.
            monitor.startScanning()
            XCTAssertTrue(monitor.isScanningForDevices)
            XCTAssertEqual(monitor.connectionState, .connected(expectedConnected))

            let stopScanBefore = transport.stopScanCount
            let stream = monitor.events
            var emittedStates: [DJIMicConnectionState] = []
            let collector = Task { @MainActor in
                for await event in stream {
                    if case .connectionChanged(let state) = event {
                        emittedStates.append(state)
                    }
                }
            }
            await Task.yield()

            // Reselect the already-connected transmitter: stops manual scan, NO redundant connect, NO state drop!
            monitor.connect(to: mic)
            try? await Task.sleep(for: .milliseconds(5))
            collector.cancel()

            XCTAssertFalse(monitor.isScanningForDevices)
            XCTAssertEqual(transport.stopScanCount, stopScanBefore + 1)
            XCTAssertEqual(transport.connectIDs, [mic.id], "Must not issue a redundant connect for already-connected device")
            XCTAssertEqual(monitor.connectedDevice, expectedConnected)
            XCTAssertEqual(monitor.connectionState, .connected(expectedConnected))
            XCTAssertTrue(emittedStates.isEmpty, "Must not emit .connecting or drop link state on idempotent reselect")

            // Calling connect(to: mic) again when already not scanning is a strict no-op.
            monitor.connect(to: mic)
            XCTAssertEqual(transport.stopScanCount, stopScanBefore + 1)
            XCTAssertEqual(transport.connectIDs, [mic.id])
            XCTAssertEqual(monitor.connectionState, .connected(expectedConnected))

            // Button detector baseline remained intact across idempotent reselect.
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 2, flags: 0x11), from: mic.id)
            XCTAssertEqual(toggles, [true])
        }.value
    }

    /// Regression for #1247 (P2): rapidly switching A -> B -> A before A's asynchronous `didDisconnect`
    /// callback arrives must defer invoking `transport.connect(A)` until A's stale cancel callback is
    /// consumed, and must never let the stale `didDisconnect(A)` tear down the replacement connection.
    func testMonitorDefersSameUUIDReconnectUntilPendingCancellationCallbackConsumed() async {
        await MainActor.run {
            let micA = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-A", rssi: -45)
            let micB = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-B", rssi: -55)
            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [
                    DJIMicBLEAdvertisement(id: micA.id, advertisedName: micA.name, peripheralName: micA.name, serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString], rssi: -45),
                    DJIMicBLEAdvertisement(id: micB.id, advertisedName: micB.name, peripheralName: micB.name, serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString], rssi: -55),
                ],
                cachedIDs: [micA.id, micB.id],
                autoCompleteConnect: false,
                deferCancelDisconnect: true
            )
            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)

            // 1. Connect and subscribe to A.
            monitor.connect(to: micA)
            XCTAssertEqual(transport.connectIDs, [micA.id])
            transport.completeConnectAndSubscribe(peripheralID: micA.id, name: micA.name)
            XCTAssertEqual(monitor.connectedDevice?.id, micA.id)

            // 2. Switch to B -> cancels A asynchronously and initiates connect(B).
            monitor.connect(to: micB)
            XCTAssertEqual(transport.cancelConnectionIDs, [micA.id])
            XCTAssertEqual(transport.connectIDs, [micA.id, micB.id])
            XCTAssertEqual(monitor.connectionState, .connecting(micB))

            // 3. Rapidly reselect A BEFORE A's stale `didDisconnect` arrives!
            //    Must cancel B and DEFER `transport.connect(A)` until `didDisconnect(A)` is consumed.
            monitor.connect(to: micA)
            XCTAssertEqual(transport.cancelConnectionIDs, [micA.id, micB.id])
            XCTAssertEqual(transport.connectIDs, [micA.id, micB.id], "Must defer connect(A) while A's cancellation is still in flight")
            XCTAssertEqual(monitor.connectionState, .connecting(micA))

            // 4. Stale `didDisconnect(A)` from step 2 arrives:
            //    Must NOT tear down the new attempt for A; must consume the cancel and issue `connect(A)` now!
            transport.emitDisconnect(peripheralID: micA.id)
            XCTAssertEqual(transport.connectIDs, [micA.id, micB.id, micA.id], "Consuming stale didDisconnect(A) must flush deferred connect(A)")
            XCTAssertEqual(monitor.connectionState, .connecting(micA))

            // 5. Stale `didDisconnect(B)` from step 3 arrives: ignored without affecting A.
            transport.emitDisconnect(peripheralID: micB.id)
            XCTAssertEqual(monitor.connectionState, .connecting(micA))

            // 6. Replacement connection to A completes cleanly.
            transport.completeConnectAndSubscribe(peripheralID: micA.id, name: micA.name)
            XCTAssertEqual(monitor.connectedDevice?.id, micA.id)
            XCTAssertEqual(monitor.connectionState, .connected(DJIMicDevice(id: micA.id, name: micA.name)))

            // 7. Disconnect then immediately reselect A before `didDisconnect(A)` arrives also defers cleanly.
            monitor.disconnect()
            XCTAssertEqual(transport.cancelConnectionIDs, [micA.id, micB.id, micA.id])
            monitor.connect(to: micA)
            XCTAssertEqual(transport.connectIDs, [micA.id, micB.id, micA.id], "Disconnect-then-rapid-connect(A) must also defer until didDisconnect(A)")
            transport.emitDisconnect(peripheralID: micA.id)
            XCTAssertEqual(transport.connectIDs, [micA.id, micB.id, micA.id, micA.id])
            transport.completeConnectAndSubscribe(peripheralID: micA.id, name: micA.name)
            XCTAssertEqual(monitor.connectedDevice?.id, micA.id)
        }
    }

    /// Regression for #1248 (P2): reconnect backoff must reset ONLY on successful GATT subscription
    /// (`transportDidSubscribe`), NOT on raw `transportDidConnect`, so repeated connect-then-GATT-failure
    /// cycles back off exponentially and trigger scan fallback.
    func testMonitorReconnectBackoffResetsOnlyOnSubscribeNotRawDidConnect() async {
        await Task { @MainActor in
            let mic = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-backoff", rssi: -50)
            let ad = DJIMicBLEAdvertisement(
                id: mic.id,
                advertisedName: mic.name,
                peripheralName: mic.name,
                serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                rssi: -50
            )
            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [ad],
                cachedIDs: [mic.id],
                autoCompleteConnect: false,
                emitAdvertisementsOnScan: false
            )
            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
            let timer = ControlledReconnectSleep()
            monitor.reconnectSleep = timer.sleep

            // Initial connection succeeds through GATT subscribe, then drops unexpectedly.
            monitor.connect(to: mic)
            transport.completeConnectAndSubscribe(peripheralID: mic.id, name: mic.name)
            XCTAssertEqual(monitor.connectedDevice?.id, mic.id)

            // Drop 1 -> schedules backoff attempt 0 (1s delay, direct connect).
            transport.emitDisconnect(peripheralID: mic.id)
            await timer.fire()
            XCTAssertEqual(timer.delays, [1])
            XCTAssertEqual(transport.connectIDs.count, 2)
            XCTAssertEqual(transport.startScanCount, 0)

            // Retry 1 connects at BLE link layer (`didConnect`) but GATT setup fails (`didDisconnect` without subscribe)!
            // Backoff MUST NOT reset — next delay must be 2s and trigger scan fallback, which re-arms the next 4s attempt.
            transport.emitConnectOnly(peripheralID: mic.id, name: mic.name)
            transport.emitDisconnect(peripheralID: mic.id)
            await timer.fire()
            XCTAssertEqual(timer.delays, [1, 2, 4], "Raw didConnect without subscribe must NOT reset backoff to 1s")
            XCTAssertEqual(transport.startScanCount, 1, "Second consecutive failure must trigger scan fallback")

            // Scan fallback discovers mic (cancelling the re-armed timer), connects at BLE link layer,
            // and GATT fails again -> next delay MUST still be 4s: the cancelled timer was not an attempt.
            transport.emitDiscovery(ad)
            timer.cancel()
            XCTAssertEqual(transport.connectIDs.count, 3)
            transport.emitConnectOnly(peripheralID: mic.id, name: mic.name)
            transport.emitDisconnect(peripheralID: mic.id)
            await timer.fire()
            XCTAssertEqual(timer.delays, [1, 2, 4, 4], "Backoff must continue progressing exponentially until subscribe succeeds")
            XCTAssertEqual(transport.connectIDs.count, 4)
            XCTAssertEqual(transport.startScanCount, 1, "The third attempt is a direct connect again")

            // Now subscription finally succeeds -> backoff MUST reset back to 1s on a later disconnect!
            transport.completeConnectAndSubscribe(peripheralID: mic.id, name: mic.name)
            XCTAssertEqual(monitor.connectedDevice?.id, mic.id)
            transport.emitDisconnect(peripheralID: mic.id)
            await timer.fire()
            XCTAssertEqual(timer.delays, [1, 2, 4, 4, 1], "Successful GATT subscribe must reset backoff counter to 1s")

            // Clean up any pending task before returning.
            monitor.disconnect()
            timer.cancel()
        }.value
    }

    /// Regression for #1251 (P2): a reconnect scan fallback that finds nothing (the mic is off or
    /// not advertising) must not end the reconnect: the backoff keeps scheduling attempts.
    func testMonitorKeepsReconnectingAfterAScanFallbackFindsNothing() async {
        await Task { @MainActor in
            let mic = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-silent", rssi: -50)
            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [],
                cachedIDs: [mic.id],
                autoCompleteConnect: false,
                emitAdvertisementsOnScan: false
            )
            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
            let timer = ControlledReconnectSleep()
            monitor.reconnectSleep = timer.sleep

            monitor.connect(to: mic)
            transport.completeConnectAndSubscribe(peripheralID: mic.id, name: mic.name)
            transport.emitDisconnect(peripheralID: mic.id)

            // Attempt 1: direct connect, which fails.
            await timer.fire()
            XCTAssertEqual(transport.connectIDs.count, 2)
            transport.emitDisconnect(peripheralID: mic.id)

            // Attempt 2: scan fallback, which finds nothing.
            await timer.fire()
            XCTAssertEqual(transport.startScanCount, 1)
            XCTAssertEqual(timer.delays, [1, 2, 4], "An empty scan fallback must schedule the next attempt")
            guard timer.isWaiting else {
                XCTFail("No reconnect timer is pending after the scan fallback")
                monitor.disconnect()
                return
            }
            XCTAssertEqual(monitor.connectionState, .reconnecting(DJIMicDevice(id: mic.id, name: mic.name)))

            // Attempt 3 fires and connects directly while the scan has still found nothing.
            await timer.fire()
            XCTAssertEqual(transport.connectIDs.count, 3)
            XCTAssertFalse(timer.isWaiting, "A pending direct connect does not need another timer")

            monitor.disconnect()
            timer.cancel()
        }.value
    }

    /// Regression for #1252 (P2): a reconnect timer waiting out its backoff must neither keep a
    /// released monitor alive nor reconnect for it.
    func testReleasedMonitorPendingReconnectTimerNeitherRetainsNorReconnects() async {
        await Task { @MainActor in
            let mic = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-released", rssi: -50)
            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [],
                cachedIDs: [mic.id],
                autoCompleteConnect: false
            )
            let timer = ControlledReconnectSleep()
            var monitor: DJIMicMonitor? = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
            weak var weakMonitor = monitor
            monitor?.reconnectSleep = timer.sleep
            monitor?.connect(to: mic)
            transport.completeConnectAndSubscribe(peripheralID: mic.id, name: mic.name)
            transport.emitDisconnect(peripheralID: mic.id)
            await timer.waitUntilScheduled()

            monitor = nil
            XCTAssertNil(weakMonitor, "A pending reconnect timer must not keep the monitor alive")

            await timer.fire()
            XCTAssertEqual(transport.connectIDs, [mic.id], "A released monitor must not reconnect")
        }.value
    }

    /// Regression for #1253 (P2): while a reselected mic waits for its own retiring link to finish
    /// cancelling, that link's frames must not reach the button detector; the replacement's frames
    /// count once it subscribes.
    func testDeferredReconnectIgnoresButtonFramesUntilSubscribed() async {
        await MainActor.run {
            let mic = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-A", rssi: -45)
            let transport = RecordingDJIMicBLETransport(
                initialAvailability: .poweredOn,
                advertisements: [],
                cachedIDs: [mic.id],
                autoCompleteConnect: false,
                deferCancelDisconnect: true
            )
            let monitor = DJIMicMonitor(transport: transport, autoReconnect: true, scanForAllServices: true)
            var toggles: [Bool] = []
            monitor.onButtonToggle = { toggles.append($0) }

            monitor.connect(to: mic)
            transport.completeConnectAndSubscribe(peripheralID: mic.id, name: mic.name)

            // Disconnect, then reselect before the cancellation callback: the connect is deferred.
            monitor.disconnect()
            monitor.connect(to: mic)
            XCTAssertEqual(transport.connectIDs, [mic.id])

            // The retiring link still delivers a baseline frame and a button edge.
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 1, flags: 0x01), from: mic.id)
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 2, flags: 0x11), from: mic.id)
            XCTAssertEqual(toggles, [], "A retiring link's button edge must not toggle recording")

            // The cancellation lands, the deferred connect goes out, and frames still wait for subscribe.
            transport.emitDisconnect(peripheralID: mic.id)
            XCTAssertEqual(transport.connectIDs, [mic.id, mic.id])
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 3, flags: 0x01), from: mic.id)
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 4, flags: 0x11), from: mic.id)
            XCTAssertEqual(toggles, [], "A link still connecting is not a data source")

            transport.completeConnectAndSubscribe(peripheralID: mic.id, name: mic.name)
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 5, flags: 0x01), from: mic.id)
            transport.emitNotification(Self.makeValidTelemetryData(sequence: 6, flags: 0x11), from: mic.id)
            XCTAssertEqual(toggles, [true], "The subscribed replacement link delivers button edges")
        }
    }

    /// Regression for #1249 (P2): explicit `connectSaved(uuid:)` for an uncached peripheral must
    /// preserve its explicit pending connect intent across manual discovery even when `autoReconnect == false`,
    /// both connecting if discovered during manual scan AND resuming target scan if manual scan stops early.
    func testMonitorExplicitConnectSavedSurvivesManualDiscoveryWithAutoReconnectDisabled() async {
        await MainActor.run {
            let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-saved", rssi: -47)
            let savedAd = DJIMicBLEAdvertisement(
                id: saved.id,
                advertisedName: saved.name,
                peripheralName: saved.name,
                serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                rssi: -47
            )

            // Part A: `saved` advertises while manual discovery is active with `autoReconnect == false`.
            do {
                let transport = RecordingDJIMicBLETransport(
                    initialAvailability: .poweredOn,
                    advertisements: [savedAd],
                    cachedIDs: [],
                    emitAdvertisementsOnScan: false
                )
                let monitor = DJIMicMonitor(transport: transport, autoReconnect: false, scanForAllServices: true)

                monitor.connectSaved(uuid: saved.id, name: saved.name)
                XCTAssertEqual(monitor.connectionState, .connecting(DJIMicDevice(id: saved.id, name: saved.name)))
                XCTAssertEqual(transport.startScanCount, 1)
                XCTAssertFalse(monitor.isScanningForDevices)

                // User starts manual discovery while uncached `connectSaved` is still waiting.
                monitor.startScanning()
                XCTAssertTrue(monitor.isScanningForDevices)
                XCTAssertEqual(monitor.connectionState, .connecting(DJIMicDevice(id: saved.id, name: saved.name)))

                // Saved peripheral advertises during manual discovery: MUST connect even with `autoReconnect == false`!
                transport.emitDiscovery(savedAd)
                XCTAssertEqual(transport.connectIDs, [saved.id])
                XCTAssertEqual(monitor.connectedDevice?.id, saved.id)
                XCTAssertEqual(monitor.connectionState, .connected(DJIMicDevice(id: saved.id, name: saved.name)))
                XCTAssertTrue(monitor.isScanningForDevices, "Connecting saved target during manual discovery preserves manual scan until user stops it")
            }

            // Part B: User stops manual discovery BEFORE `saved` advertises with `autoReconnect == false`:
            // must resume target scan instead of leaving `.connecting` stranded with no active scan.
            do {
                let transport = RecordingDJIMicBLETransport(
                    initialAvailability: .poweredOn,
                    advertisements: [savedAd],
                    cachedIDs: [],
                    emitAdvertisementsOnScan: false
                )
                let monitor = DJIMicMonitor(transport: transport, autoReconnect: false, scanForAllServices: true)

                monitor.connectSaved(uuid: saved.id, name: saved.name)
                XCTAssertEqual(transport.startScanCount, 1)

                monitor.startScanning()
                XCTAssertTrue(monitor.isScanningForDevices)
                let scansBeforeStop = transport.startScanCount

                // Stop manual discovery before `saved` is seen: must resume target scan!
                monitor.stopScanning()
                XCTAssertFalse(monitor.isScanningForDevices)
                XCTAssertEqual(monitor.connectionState, .connecting(DJIMicDevice(id: saved.id, name: saved.name)))
                XCTAssertEqual(transport.startScanCount, scansBeforeStop + 1, "Stopping manual discovery must resume target scan for pending connectSaved")

                // When `saved` later advertises, the resumed target scan connects and stops scanning.
                let stopsBeforeDiscover = transport.stopScanCount
                transport.emitDiscovery(savedAd)
                XCTAssertEqual(transport.connectIDs, [saved.id])
                XCTAssertEqual(transport.stopScanCount, stopsBeforeDiscover + 1)
                XCTAssertEqual(monitor.connectedDevice?.id, saved.id)
                XCTAssertEqual(monitor.connectionState, .connected(DJIMicDevice(id: saved.id, name: saved.name)))
            }
        }
    }

    // MARK: - Cross-Platform DJIMicKit Model Tests

    func testDJIMicKitCrossPlatformModels() {
        let device = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d", rssi: -54)
        let telemetry = DJIMicTelemetry(sequence: 7, isRecording: true)

        XCTAssertFalse(DJIMicConnectionState.idle.isConnected)
        XCTAssertNil(DJIMicConnectionState.scanning.activeDevice)
        XCTAssertEqual(DJIMicConnectionState.connecting(device).activeDevice, device)
        XCTAssertTrue(DJIMicConnectionState.connected(device).isConnected)
        XCTAssertEqual(DJIMicConnectionState.reconnecting(device).activeDevice, device)

        let event = DJIMicEvent.buttonToggled(isRecording: true, telemetry: telemetry)
        XCTAssertEqual(event, .buttonToggled(isRecording: true, telemetry: telemetry))
    }
}

/// Drives `DJIMicMonitor.reconnectSleep` by hand: records each requested delay and holds the
/// timer until the test fires it (`true`) or cancels it (`false`, as a cancelled `Task.sleep` returns).
@MainActor
private final class ControlledReconnectSleep {
    private(set) var delays: [Int] = []
    private var pending: CheckedContinuation<Bool, Never>?
    private var entered: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { pending != nil }

    var sleep: @MainActor (Int) async -> Bool {
        { [self] delay in
            delays.append(delay)
            return await withCheckedContinuation { continuation in
                pending = continuation
                entered?.resume()
                entered = nil
            }
        }
    }

    func waitUntilScheduled() async {
        guard pending == nil else { return }
        await withCheckedContinuation { entered = $0 }
    }

    /// Ends the pending delay and gives the timer task time to act on it.
    func fire() async {
        await waitUntilScheduled()
        resume(returning: true)
        try? await Task.sleep(for: .milliseconds(5))
    }

    func cancel() {
        resume(returning: false)
    }

    private func resume(returning completed: Bool) {
        let continuation = pending
        pending = nil
        continuation?.resume(returning: completed)
    }
}

@MainActor
private final class RecordingDJIMicBLETransport: DJIMicBLETransport {
    weak var delegate: (any DJIMicBLETransportDelegate)?
    private(set) var availability: DJIMicBluetoothAvailability
    private let advertisements: [DJIMicBLEAdvertisement]
    private var cachedIDs: Set<UUID>
    private let autoCompleteConnect: Bool
    private let deferCancelDisconnect: Bool
    private let emitAdvertisementsOnScan: Bool

    private(set) var activateCount = 0
    private(set) var deactivateCount = 0
    private(set) var resetSessionCount = 0
    private(set) var startScanCount = 0
    private(set) var stopScanCount = 0
    private(set) var connectIDs: [UUID] = []
    private(set) var cancelConnectionIDs: [UUID?] = []
    private(set) var acceptedAdvertisementIDs: Set<UUID> = []
    private var isScanning = false

    init(
        initialAvailability: DJIMicBluetoothAvailability,
        advertisements: [DJIMicBLEAdvertisement],
        cachedIDs: Set<UUID>,
        autoCompleteConnect: Bool = true,
        deferCancelDisconnect: Bool = false,
        emitAdvertisementsOnScan: Bool = true
    ) {
        self.availability = initialAvailability
        self.advertisements = advertisements
        self.cachedIDs = cachedIDs
        self.autoCompleteConnect = autoCompleteConnect
        self.deferCancelDisconnect = deferCancelDisconnect
        self.emitAdvertisementsOnScan = emitAdvertisementsOnScan
    }

    func activate() {
        activateCount += 1
    }

    func deactivate() {
        deactivateCount += 1
        isScanning = false
        cachedIDs.removeAll()
    }

    func resetSession() {
        resetSessionCount += 1
        isScanning = false
        cachedIDs.removeAll()
    }

    func setAvailability(_ availability: DJIMicBluetoothAvailability) {
        self.availability = availability
        delegate?.transportDidUpdateAvailability(availability)
    }

    func startScan(scanForAllServices: Bool) {
        startScanCount += 1
        isScanning = true
        guard emitAdvertisementsOnScan else { return }
        for ad in advertisements {
            guard isScanning else { break }
            if delegate?.transportDidDiscover(ad) == true {
                cachedIDs.insert(ad.id)
                acceptedAdvertisementIDs.insert(ad.id)
            }
        }
    }

    func stopScan() {
        stopScanCount += 1
        isScanning = false
    }

    func hasCachedPeripheral(id: UUID) -> Bool {
        availability == .poweredOn && cachedIDs.contains(id)
    }

    func connect(peripheralID: UUID) {
        connectIDs.append(peripheralID)
        guard autoCompleteConnect else { return }
        let name = advertisements.first(where: { $0.id == peripheralID })?.advertisedName
        delegate?.transportDidConnect(peripheralID: peripheralID, peripheralName: name)
        delegate?.transportDidSubscribe(peripheralID: peripheralID, peripheralName: name)
    }

    @discardableResult
    func cancelConnection(peripheralID: UUID?) -> Bool {
        cancelConnectionIDs.append(peripheralID)
        return deferCancelDisconnect && peripheralID != nil
    }

    func emitDiscovery(_ ad: DJIMicBLEAdvertisement) {
        if delegate?.transportDidDiscover(ad) == true {
            cachedIDs.insert(ad.id)
            acceptedAdvertisementIDs.insert(ad.id)
        }
    }

    func emitConnectOnly(peripheralID: UUID, name: String? = nil) {
        delegate?.transportDidConnect(peripheralID: peripheralID, peripheralName: name)
    }

    func completeConnectAndSubscribe(peripheralID: UUID, name: String? = nil) {
        delegate?.transportDidConnect(peripheralID: peripheralID, peripheralName: name)
        delegate?.transportDidSubscribe(peripheralID: peripheralID, peripheralName: name)
    }

    func emitNotification(_ data: Data, from peripheralID: UUID) {
        delegate?.transportDidReceiveNotification(data, from: peripheralID)
    }

    func emitDisconnect(peripheralID: UUID) {
        delegate?.transportDidDisconnect(peripheralID: peripheralID)
    }
}
