import Foundation

/// Errors thrown while validating and decoding a DJI Mic DUML notification frame.
public enum DJIMicParseError: Error, Equatable, Hashable, Sendable {
    /// Fewer than 4 bytes were received, so the DUML header cannot be read.
    case tooShortForHeader(actual: Int)

    /// Byte `0` was not the DJI DUML start-of-frame marker (`0x55`).
    case invalidSOF(UInt8)

    /// Byte `3` did not match the computed DUML CRC-8 of bytes `0..<3`.
    case invalidHeaderCRC(expected: UInt8, actual: UInt8)

    /// The 10-bit length encoded in bytes `1..2` is smaller than the minimum DUML frame size (13 bytes).
    case invalidDeclaredLength(Int)

    /// The packet had a valid DUML header but fewer bytes than declared (commonly caused by a 20-byte ATT MTU).
    case truncatedFrame(expected: Int, actual: Int)

    /// The trailing 2-byte little-endian CRC-16 did not match bytes `0..<(declaredLength - 2)`.
    case invalidFrameCRC(expected: UInt16, actual: UInt16)

    /// The packet is a valid DUML frame, but not a DJI Mic telemetry frame (`cmdSet=0x5B, cmdID=0x03, subType=0x02`).
    case notTelemetryFrame(cmdSet: UInt8, cmdID: UInt8, subType: UInt8?)
}

/// A validated DJI DUML (DJI Unified Markup Language) binary frame.
public struct DUMLFrame: Equatable, Hashable, Sendable {
    /// Start-of-frame byte (`0x55`).
    public static let sofByte: UInt8 = 0x55

    /// Header size protected by CRC-8 (SOF + length/version + CRC-8).
    public static let headerSize = 4

    /// Minimum valid DUML frame length: 11-byte envelope header + 2-byte CRC-16.
    public static let minimumFrameSize = 13

    /// Protocol version from bits `2...7` of byte `2` (observed as `1` on DJI Mic 3).
    public let version: UInt8

    /// Total frame length in bytes decoded from bytes `1` and `2 & 0x03`.
    public let declaredLength: Int

    /// Header CRC-8 value from byte `3`.
    public let headerCRC: UInt8

    /// Sender address byte (`pkt[4]`).
    public let sender: UInt8

    /// Receiver address byte (`pkt[5]`).
    public let receiver: UInt8

    /// Little-endian 16-bit sequence / tick counter (`pkt[6..7]`).
    public let sequence: UInt16

    /// Command type / ACK flags byte (`pkt[8]`).
    public let commandType: UInt8

    /// Command set identifier (`pkt[9]`, `0x5B` for DJI Mic).
    public let commandSet: UInt8

    /// Command identifier (`pkt[10]`, `0x03` for telemetry/device info, `0x04` for heartbeat).
    public let commandID: UInt8

    /// Payload bytes (`pkt[11..<(declaredLength - 2)]`).
    public let payload: Data

    /// Trailing little-endian CRC-16 value (`pkt[(declaredLength - 2)..<declaredLength]`).
    public let frameCRC: UInt16

    /// Exact raw frame bytes (`0..<declaredLength`).
    public let rawData: Data

    /// Parses and validates a single DUML frame from raw notification bytes.
    public init(data: Data) throws {
        let bytes = Array(data)
        guard bytes.count >= Self.headerSize else {
            throw DJIMicParseError.tooShortForHeader(actual: bytes.count)
        }
        guard bytes[0] == Self.sofByte else {
            throw DJIMicParseError.invalidSOF(bytes[0])
        }

        let expectedHeaderCRC = DUMLCRC.crc8(bytes[0..<3])
        guard bytes[3] == expectedHeaderCRC else {
            throw DJIMicParseError.invalidHeaderCRC(expected: expectedHeaderCRC, actual: bytes[3])
        }

        let declaredLength = Int(bytes[1]) | (Int(bytes[2] & 0x03) << 8)
        guard declaredLength >= Self.minimumFrameSize else {
            throw DJIMicParseError.invalidDeclaredLength(declaredLength)
        }
        guard bytes.count >= declaredLength else {
            throw DJIMicParseError.truncatedFrame(expected: declaredLength, actual: bytes.count)
        }

        let bodyEnd = declaredLength - 2
        let expectedFrameCRC = DUMLCRC.crc16(bytes[0..<bodyEnd])
        let actualFrameCRC = UInt16(bytes[bodyEnd]) | (UInt16(bytes[bodyEnd + 1]) << 8)
        guard actualFrameCRC == expectedFrameCRC else {
            throw DJIMicParseError.invalidFrameCRC(expected: expectedFrameCRC, actual: actualFrameCRC)
        }

        self.version = bytes[2] >> 2
        self.declaredLength = declaredLength
        self.headerCRC = bytes[3]
        self.sender = bytes[4]
        self.receiver = bytes[5]
        self.sequence = UInt16(bytes[6]) | (UInt16(bytes[7]) << 8)
        self.commandType = bytes[8]
        self.commandSet = bytes[9]
        self.commandID = bytes[10]
        self.payload = Data(bytes[11..<bodyEnd])
        self.frameCRC = actualFrameCRC
        self.rawData = Data(bytes[0..<declaredLength])
    }
}

/// Decoded DJI Mic telemetry frame (`len=48`, `cmdSet=0x5B`, `cmdID=0x03`, `subType=0x02`).
public struct DJIMicTelemetry: Equatable, Hashable, Sendable {
    /// Expected length in bytes of a DJI Mic 3 telemetry frame (`0x30`).
    public static let expectedFrameLength = 48

    /// DUML command set for DJI Mic packets (`0x5B`).
    public static let commandSet: UInt8 = 0x5B

    /// DUML command ID for DJI Mic status/info packets (`0x03`).
    public static let commandID: UInt8 = 0x03

    /// Telemetry sub-type byte at packet offset `14` (payload offset `3`).
    public static let telemetrySubType: UInt8 = 0x02

    /// Payload offset of the sub-type byte (`pkt[14]`).
    public static let subTypePayloadOffset = 3

    /// Payload offset of the status flags byte (`pkt[23]`).
    public static let flagsPayloadOffset = 12

    /// Packet offset of the status flags byte (`pkt[23]`).
    public static let flagsPacketOffset = 23

    /// Bitmask inside ``flags`` representing the transmitter's internal recording / button toggle state (`0x10`).
    public static let recordingBitMask: UInt8 = 0x10

    /// Little-endian 16-bit DUML sequence / millisecond counter from `pkt[6..7]`.
    public let sequence: UInt16

    /// Whether the recording / button-toggle bit (`pkt[23] & 0x10`) is active.
    public let isRecording: Bool

    /// Raw status flags byte from `pkt[23]` (observed `0x01` idle, `0x11` recording).
    public let flags: UInt8

    /// Exact raw frame bytes of the validated telemetry notification.
    public let rawData: Data

    /// Creates a telemetry value directly (useful for unit tests and previews).
    public init(sequence: UInt16, isRecording: Bool, flags: UInt8? = nil, rawData: Data = Data()) {
        self.sequence = sequence
        self.isRecording = isRecording
        self.flags = flags ?? (isRecording ? (0x01 | Self.recordingBitMask) : 0x01)
        self.rawData = rawData
    }

    /// Parses and validates raw BLE notification bytes as a DJI Mic telemetry frame.
    public init(data: Data) throws {
        let frame = try DUMLFrame(data: data)
        try self.init(frame: frame)
    }

    /// Extracts DJI Mic telemetry from a validated ``DUMLFrame``.
    public init(frame: DUMLFrame) throws {
        let payloadBytes = Array(frame.payload)
        let subType: UInt8? = payloadBytes.count > Self.subTypePayloadOffset
            ? payloadBytes[Self.subTypePayloadOffset]
            : nil

        guard
            frame.commandSet == Self.commandSet,
            frame.commandID == Self.commandID,
            subType == Self.telemetrySubType,
            payloadBytes.count > Self.flagsPayloadOffset
        else {
            throw DJIMicParseError.notTelemetryFrame(
                cmdSet: frame.commandSet,
                cmdID: frame.commandID,
                subType: subType
            )
        }

        let flags = payloadBytes[Self.flagsPayloadOffset]
        self.sequence = frame.sequence
        self.flags = flags
        self.isRecording = (flags & Self.recordingBitMask) != 0
        self.rawData = frame.rawData
    }
}

/// Decoded DJI Mic device-info frame (`len=52`, `cmdSet=0x5B`, `cmdID=0x03`, `subType=0x01`).
///
/// Verified against all 23 device-info frames in the DJI Mic 3 capture (serial `9SFXNB6024Y84X`,
/// advertised short ID `f8a77d`).
public struct DJIMicDeviceInfo: Equatable, Hashable, Sendable {
    /// Device-info sub-type byte at packet offset `14` (payload offset `3`).
    public static let deviceInfoSubType: UInt8 = 0x01

    /// Little-endian 16-bit DUML sequence counter from `pkt[6..7]`.
    public let sequence: UInt16

    /// Printable ASCII serial number from packet bytes `24..<38`, if present and valid ASCII.
    public let serialNumber: String?

    /// Printable ASCII short transmitter ID (e.g. `"f8a77d"`) from the length-prefixed field at byte `43`, if valid.
    public let shortDeviceID: String?

    /// Exact raw frame bytes of the validated device-info notification.
    public let rawData: Data

    /// Decodes a ``DJIMicDeviceInfo`` from a validated ``DUMLFrame``, returning `nil` if the frame is not a device-info frame.
    public init?(frame: DUMLFrame) {
        let payloadBytes = Array(frame.payload)
        guard
            frame.commandSet == DJIMicTelemetry.commandSet,
            frame.commandID == DJIMicTelemetry.commandID,
            payloadBytes.count > DJIMicTelemetry.subTypePayloadOffset,
            payloadBytes[DJIMicTelemetry.subTypePayloadOffset] == Self.deviceInfoSubType
        else {
            return nil
        }

        let raw = Array(frame.rawData)
        self.sequence = frame.sequence
        self.rawData = frame.rawData

        if raw.count >= 38 {
            self.serialNumber = Self.decodePrintableASCII(raw[24..<38])
        } else {
            self.serialNumber = nil
        }

        if raw.count > 44 {
            let idLength = Int(raw[43])
            let idEnd = 44 + idLength
            if idLength > 0, idEnd <= raw.count - 2 {
                self.shortDeviceID = Self.decodePrintableASCII(raw[44..<idEnd])
            } else {
                self.shortDeviceID = nil
            }
        } else {
            self.shortDeviceID = nil
        }
    }

    private static func decodePrintableASCII(_ slice: ArraySlice<UInt8>) -> String? {
        guard !slice.isEmpty, slice.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            return nil
        }
        return String(bytes: slice, encoding: .ascii)
    }
}
