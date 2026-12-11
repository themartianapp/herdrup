import Foundation

/// A single BLE GATT notification parsed from a `gatttool` capture log.
public struct DJIMicCapturePacket: Equatable, Hashable, Sendable {
    /// 1-based LF-delimited line number in the capture log.
    public let lineNumber: Int

    /// Optional leading Unix timestamp (seconds) on the log line.
    public let timestamp: Double?

    /// GATT characteristic value handle (e.g. `0x8005`).
    public let handle: UInt16

    /// Raw notification payload bytes.
    public let data: Data

    public init(lineNumber: Int, timestamp: Double?, handle: UInt16, data: Data) {
        self.lineNumber = lineNumber
        self.timestamp = timestamp
        self.handle = handle
        self.data = data
    }
}

/// Parses `gatttool` notification logs (including embedded `\r` carriage returns and ANSI escapes)
/// into structured ``DJIMicCapturePacket`` entries for deterministic replay and diagnostics.
public enum DJIMicCaptureParser: Sendable {
    private static let notificationMarker = "Notification handle = 0x"
    private static let valueMarker = " value: "

    /// Parses all `Notification handle = 0x.... value: ...` entries from a `gatttool` log.
    public static func parse(log: String) -> [DJIMicCapturePacket] {
        // Split strictly on LF (0x0A) so embedded CR (0x0D) from gatttool prompts stays on the same logical line
        // as its leading timestamp.
        let rawLines = log.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        var packets: [DJIMicCapturePacket] = []
        packets.reserveCapacity(rawLines.count)

        for (index, lineBytes) in rawLines.enumerated() {
            let line = String(decoding: lineBytes, as: UTF8.self)
            guard let markerRange = line.range(of: notificationMarker) else {
                continue
            }
            guard let valueRange = line.range(of: valueMarker, range: markerRange.upperBound..<line.endIndex) else {
                continue
            }

            let handleHex = line[markerRange.upperBound..<valueRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let handle = UInt16(handleHex, radix: 16) else {
                continue
            }

            let hexField = line[valueRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = parseHexBytes(hexField) else {
                continue
            }

            let timestamp = parseLeadingTimestamp(line)
            packets.append(
                DJIMicCapturePacket(
                    lineNumber: index + 1,
                    timestamp: timestamp,
                    handle: handle,
                    data: data
                )
            )
        }

        return packets
    }

    private static func parseLeadingTimestamp(_ line: String) -> Double? {
        guard let firstTokenEnd = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\r" }) else {
            return nil
        }
        let token = line[..<firstTokenEnd]
        guard token.contains(".") else { return nil }
        return Double(token)
    }

    private static func parseHexBytes(_ text: String) -> Data? {
        let tokens = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !tokens.isEmpty else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokens.count)
        for token in tokens {
            guard token.count == 2, let byte = UInt8(token, radix: 16) else {
                return nil
            }
            bytes.append(byte)
        }
        return Data(bytes)
    }
}
