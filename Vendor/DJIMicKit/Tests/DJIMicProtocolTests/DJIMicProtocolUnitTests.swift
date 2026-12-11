import DJIMicKit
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
        // WITHOUT erasing reconnectTarget!
        let startEffect = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertTrue(startEffect.cancelReconnectTimer)
        XCTAssertTrue(startEffect.startBLEScan)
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

    func testManualScanWhileReconnectingAllowsDiscoveringSavedDeviceAndSwitchingToAnother() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        let other = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-a1c902")
        var state = DJIMicScanReconnectState()

        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: false, bluetoothAvailability: .poweredOn)
        XCTAssertTrue(state.isReconnectScanActive)
        XCTAssertFalse(state.isScanningForDevices)

        // User starts manual discovery while waiting for saved device.
        let scanEffect = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertTrue(scanEffect.startBLEScan)
        XCTAssertTrue(state.isScanningForDevices)
        XCTAssertEqual(state.reconnectTarget, saved)

        // Unrelated DJI Mic advertises: stays scanning, does not auto-connect.
        XCTAssertEqual(state.handleDiscovered(other, autoReconnect: true), .none)
        XCTAssertTrue(state.isScanningForDevices)

        // Saved DJI Mic advertises during manual scan: reconnects without terminating user scan.
        let discoveredSaved = state.handleDiscovered(saved, autoReconnect: true)
        XCTAssertEqual(
            discoveredSaved,
            .connectPeripheral(device: saved, isReconnect: true, stopBLEScan: false)
        )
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

    func testBluetoothPowerCycleClearsUserScanWhilePreservingReconnectTarget() {
        let saved = DJIMicDevice(id: UUID(), name: "DJI Mic 3 TX-f8a77d")
        var state = DJIMicScanReconnectState()

        _ = state.beginConnect(to: saved, isReconnect: false, peripheralCached: true, bluetoothAvailability: .poweredOn)
        state.handlePeripheralConnected(saved)
        state.handleSubscribed(saved)
        _ = state.startUserScan(bluetoothAvailability: .poweredOn)
        XCTAssertTrue(state.isScanningForDevices)

        let offEffect = state.bluetoothStateChanged(to: .poweredOff, autoReconnect: true)
        XCTAssertEqual(offEffect, .cancelReconnectAndStopScan)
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
