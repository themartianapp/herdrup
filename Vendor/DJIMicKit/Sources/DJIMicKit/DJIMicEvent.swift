import Foundation

/// Events emitted by ``DJIMicMonitor`` over its ``DJIMicMonitor/events`` stream.
public enum DJIMicEvent: Equatable, Hashable, Sendable {
    /// Emitted when the transmitter's recording / button-toggle bit transitions (`0 -> 1` or `1 -> 0`).
    /// Never emitted on the initial baseline frame after connecting or reconnecting.
    case buttonToggled(isRecording: Bool, telemetry: DJIMicTelemetry)

    /// Emitted for every valid decoded 48-byte DJI Mic telemetry notification.
    case telemetry(DJIMicTelemetry)

    /// Emitted when a DUML notification header declared more bytes than the ATT MTU delivered
    /// (for example, 20 bytes instead of 48 bytes).
    case truncatedMTU(expected: Int, actual: Int)

    /// Emitted whenever ``DJIMicMonitor/connectionState`` changes.
    case connectionChanged(DJIMicConnectionState)
}
