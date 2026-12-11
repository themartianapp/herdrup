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

    /// Envelope size before payload bytes (`0..<11`).
    public static let envelopeHeaderSize = 11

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

    /// Trailing little-endian CRC-16 value (`pkt[(declaredLength - 2)..<declaredLength]`).
    public let frameCRC: UInt16

    /// Exact raw frame bytes (`0..<declaredLength`). Retained as a single buffer; ``payload`` slices into it.
    public let rawData: Data

    /// Exclusive upper bound of the payload inside ``rawData`` (excludes the 2-byte trailing CRC-16).
    internal var bodyEnd: Int {
        declaredLength - 2
    }

    /// Optional sub-type byte at packet offset `14` (payload offset `3`) when present inside the payload body.
    public var subType: UInt8? {
        guard bodyEnd > DJIMicTelemetry.subTypePacketOffset,
              rawData.count >= declaredLength else {
            return nil
        }
        return rawData[rawData.index(rawData.startIndex, offsetBy: DJIMicTelemetry.subTypePacketOffset)]
    }

    /// Payload bytes (`pkt[11..<(declaredLength - 2)]`), sliced directly from ``rawData`` without copying.
    public var payload: Data {
        let start = rawData.index(rawData.startIndex, offsetBy: Self.envelopeHeaderSize)
        let end = rawData.index(rawData.startIndex, offsetBy: bodyEnd)
        return rawData[start..<end]
    }

    private init(
        version: UInt8,
        declaredLength: Int,
        headerCRC: UInt8,
        sender: UInt8,
        receiver: UInt8,
        sequence: UInt16,
        commandType: UInt8,
        commandSet: UInt8,
        commandID: UInt8,
        frameCRC: UInt16,
        rawData: Data
    ) {
        self.version = version
        self.declaredLength = declaredLength
        self.headerCRC = headerCRC
        self.sender = sender
        self.receiver = receiver
        self.sequence = sequence
        self.commandType = commandType
        self.commandSet = commandSet
        self.commandID = commandID
        self.frameCRC = frameCRC
        self.rawData = rawData
    }

    /// Parses and validates a single DUML frame directly against `data` without copying into `[UInt8]`.
    public static func parse(_ data: Data) -> Result<DUMLFrame, DJIMicParseError> {
        let validated: Result<(
            version: UInt8,
            declaredLength: Int,
            headerCRC: UInt8,
            sender: UInt8,
            receiver: UInt8,
            sequence: UInt16,
            commandType: UInt8,
            commandSet: UInt8,
            commandID: UInt8,
            frameCRC: UInt16
        ), DJIMicParseError> = data.withUnsafeBytes { rawBuffer in
            let count = rawBuffer.count
            guard count >= Self.headerSize else {
                return .failure(.tooShortForHeader(actual: count))
            }
            guard rawBuffer[0] == Self.sofByte else {
                return .failure(.invalidSOF(rawBuffer[0]))
            }

            let expectedHeaderCRC = DUMLCRC.crc8(rawBuffer[0..<3])
            let actualHeaderCRC = rawBuffer[3]
            guard actualHeaderCRC == expectedHeaderCRC else {
                return .failure(.invalidHeaderCRC(expected: expectedHeaderCRC, actual: actualHeaderCRC))
            }

            let declaredLength = Int(rawBuffer[1]) | (Int(rawBuffer[2] & 0x03) << 8)
            guard declaredLength >= Self.minimumFrameSize else {
                return .failure(.invalidDeclaredLength(declaredLength))
            }
            guard count >= declaredLength else {
                return .failure(.truncatedFrame(expected: declaredLength, actual: count))
            }

            let bodyEnd = declaredLength - 2
            let expectedFrameCRC = DUMLCRC.crc16(rawBuffer[0..<bodyEnd])
            let actualFrameCRC = UInt16(rawBuffer[bodyEnd]) | (UInt16(rawBuffer[bodyEnd + 1]) << 8)
            guard actualFrameCRC == expectedFrameCRC else {
                return .failure(.invalidFrameCRC(expected: expectedFrameCRC, actual: actualFrameCRC))
            }

            return .success((
                version: rawBuffer[2] >> 2,
                declaredLength: declaredLength,
                headerCRC: actualHeaderCRC,
                sender: rawBuffer[4],
                receiver: rawBuffer[5],
                sequence: UInt16(rawBuffer[6]) | (UInt16(rawBuffer[7]) << 8),
                commandType: rawBuffer[8],
                commandSet: rawBuffer[9],
                commandID: rawBuffer[10],
                frameCRC: actualFrameCRC
            ))
        }

        switch validated {
        case .failure(let error):
            return .failure(error)
        case .success(let fields):
            let retainedRaw: Data
            if data.count == fields.declaredLength {
                retainedRaw = data
            } else {
                let end = data.index(data.startIndex, offsetBy: fields.declaredLength)
                retainedRaw = data[data.startIndex..<end]
            }
            return .success(
                DUMLFrame(
                    version: fields.version,
                    declaredLength: fields.declaredLength,
                    headerCRC: fields.headerCRC,
                    sender: fields.sender,
                    receiver: fields.receiver,
                    sequence: fields.sequence,
                    commandType: fields.commandType,
                    commandSet: fields.commandSet,
                    commandID: fields.commandID,
                    frameCRC: fields.frameCRC,
                    rawData: retainedRaw
                )
            )
        }
    }

    /// Parses and validates a single DUML frame from raw notification bytes.
    public init(data: Data) throws {
        self = try Self.parse(data).get()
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

    /// Packet offset of the sub-type byte (`pkt[14]`).
    public static let subTypePacketOffset = DUMLFrame.envelopeHeaderSize + subTypePayloadOffset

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

    /// Non-throwing extraction of DJI Mic telemetry from a validated ``DUMLFrame``.
    /// Returns `nil` for non-telemetry DUML frames (heartbeats, device info, etc.).
    public init?(validating frame: DUMLFrame) {
        guard frame.commandSet == Self.commandSet,
              frame.commandID == Self.commandID,
              frame.subType == Self.telemetrySubType else {
            return nil
        }
        self.init(matchedFrame: frame)
    }

    /// Extracts DJI Mic telemetry payload after `(commandSet, commandID, subType)` has already matched.
    internal init?(matchedFrame frame: DUMLFrame) {
        let bodyEnd = frame.bodyEnd
        guard bodyEnd > Self.flagsPacketOffset else {
            return nil
        }

        let extracted: UInt8? = frame.rawData.withUnsafeBytes { rawBuffer in
            guard rawBuffer.count >= frame.declaredLength else {
                return nil
            }
            return rawBuffer[Self.flagsPacketOffset]
        }
        guard let flags = extracted else {
            return nil
        }

        self.sequence = frame.sequence
        self.flags = flags
        self.isRecording = (flags & Self.recordingBitMask) != 0
        self.rawData = frame.rawData
    }

    /// Extracts DJI Mic telemetry from a validated ``DUMLFrame``.
    public init(frame: DUMLFrame) throws {
        if let telemetry = DJIMicTelemetry(validating: frame) {
            self = telemetry
            return
        }

        throw DJIMicParseError.notTelemetryFrame(
            cmdSet: frame.commandSet,
            cmdID: frame.commandID,
            subType: frame.subType
        )
    }
}

/// Decoded DJI Mic device-info frame (`len=52`, `cmdSet=0x5B`, `cmdID=0x03`, `subType=0x01`).
///
/// Verified against all 23 device-info frames in the DJI Mic 3 capture (serial `9SFXNB6024Y84X`,
/// advertised short ID `f8a77d`).
public struct DJIMicDeviceInfo: Equatable, Hashable, Sendable {
    /// Device-info sub-type byte at packet offset `14` (payload offset `3`).
    public static let deviceInfoSubType: UInt8 = 0x01

    /// Packet offset where the fixed-width 14-byte ASCII serial number starts (`pkt[24..<38]`).
    public static let serialPacketOffset = 24

    /// Fixed width of the ASCII serial number field in bytes.
    public static let serialMaxLength = 14

    /// Packet offset of the short transmitter ID length byte (`pkt[43]`).
    public static let shortDeviceIDLengthPacketOffset = 43

    /// Packet offset where the short transmitter ID bytes begin (`pkt[44...]`).
    public static let shortDeviceIDPacketOffset = 44

    /// Little-endian 16-bit DUML sequence counter from `pkt[6..7]`.
    public let sequence: UInt16

    /// Printable ASCII serial number from packet bytes `24..<38`, bounded strictly within the payload body.
    public let serialNumber: String?

    /// Printable ASCII short transmitter ID (e.g. `"f8a77d"`) from the length-prefixed field at byte `43`, if valid.
    public let shortDeviceID: String?

    /// Exact raw frame bytes of the validated device-info notification.
    public let rawData: Data

    /// Decodes a ``DJIMicDeviceInfo`` from a validated ``DUMLFrame``, returning `nil` if the frame is not a device-info frame.
    public init?(frame: DUMLFrame) {
        guard frame.commandSet == DJIMicTelemetry.commandSet,
              frame.commandID == DJIMicTelemetry.commandID,
              frame.subType == Self.deviceInfoSubType else {
            return nil
        }
        self.init(matchedFrame: frame)
    }

    /// Decodes a ``DJIMicDeviceInfo`` payload after `(commandSet, commandID, subType)` has already matched.
    internal init?(matchedFrame frame: DUMLFrame) {
        let bodyEnd = frame.bodyEnd
        guard bodyEnd > DJIMicTelemetry.subTypePacketOffset else {
            return nil
        }

        let decoded: (serialNumber: String?, shortDeviceID: String?)? = frame.rawData.withUnsafeBytes { rawBuffer in
            guard rawBuffer.count >= frame.declaredLength else {
                return nil
            }

            let serialEnd = Self.serialPacketOffset + Self.serialMaxLength
            let serialNumber: String?
            if bodyEnd >= serialEnd {
                serialNumber = Self.decodePrintableASCII(rawBuffer[Self.serialPacketOffset..<serialEnd])
            } else {
                serialNumber = nil
            }

            let shortDeviceID: String?
            if bodyEnd > Self.shortDeviceIDPacketOffset {
                let idLength = Int(rawBuffer[Self.shortDeviceIDLengthPacketOffset])
                let idEnd = Self.shortDeviceIDPacketOffset + idLength
                if idLength > 0, idEnd <= bodyEnd {
                    shortDeviceID = Self.decodePrintableASCII(rawBuffer[Self.shortDeviceIDPacketOffset..<idEnd])
                } else {
                    shortDeviceID = nil
                }
            } else {
                shortDeviceID = nil
            }

            return (serialNumber, shortDeviceID)
        }

        guard let decoded else { return nil }
        self.sequence = frame.sequence
        self.serialNumber = decoded.serialNumber
        self.shortDeviceID = decoded.shortDeviceID
        self.rawData = frame.rawData
    }

    private static func decodePrintableASCII(_ slice: Slice<UnsafeRawBufferPointer>) -> String? {
        guard !slice.isEmpty, slice.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            return nil
        }
        return String(decoding: slice, as: UTF8.self)
    }
}

/// Classified DJI Mic DUML notification packet decoded in one pass without throw/catch on non-telemetry frames.
public enum DUMLPacket: Equatable, Hashable, Sendable {
    /// Validated DJI Mic telemetry frame (`cmdSet=0x5B, cmdID=0x03, subType=0x02`).
    case telemetry(DJIMicTelemetry)

    /// Validated DJI Mic device-info frame (`cmdSet=0x5B, cmdID=0x03, subType=0x01`).
    case deviceInfo(DJIMicDeviceInfo)

    /// Any other valid DUML frame (such as `cmdSet=0x5B, cmdID=0x04` heartbeats).
    case other(DUMLFrame)

    /// Classifies a validated ``DUMLFrame`` in a single dispatch without throwing on heartbeats or device-info packets.
    public static func classify(_ frame: DUMLFrame) -> DUMLPacket {
        switch (frame.commandSet, frame.commandID, frame.subType) {
        case (DJIMicTelemetry.commandSet, DJIMicTelemetry.commandID, DJIMicTelemetry.telemetrySubType):
            if let telemetry = DJIMicTelemetry(matchedFrame: frame) {
                return .telemetry(telemetry)
            }
            return .other(frame)
        case (DJIMicTelemetry.commandSet, DJIMicTelemetry.commandID, DJIMicDeviceInfo.deviceInfoSubType):
            if let deviceInfo = DJIMicDeviceInfo(matchedFrame: frame) {
                return .deviceInfo(deviceInfo)
            }
            return .other(frame)
        default:
            return .other(frame)
        }
    }

    /// Validates and classifies raw BLE notification bytes in one pass without throwing.
    public static func parse(_ data: Data) -> Result<DUMLPacket, DJIMicParseError> {
        switch DUMLFrame.parse(data) {
        case .success(let frame):
            return .success(classify(frame))
        case .failure(let error):
            return .failure(error)
        }
    }
}
