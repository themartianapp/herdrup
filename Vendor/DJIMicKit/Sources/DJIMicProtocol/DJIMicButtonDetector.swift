import Foundation

/// Outcome of feeding a validated ``DJIMicTelemetry`` frame into ``DJIMicButtonDetector``.
public enum DJIMicButtonTransition: Equatable, Hashable, Sendable {
    /// First telemetry frame after initialization or ``DJIMicButtonDetector/reset()``.
    /// Establishes the baseline recording state without emitting a button toggle.
    case baseline(isRecording: Bool)

    /// The recording / button-toggle bit flipped (`false -> true` or `true -> false`).
    case toggled(isRecording: Bool)

    /// The recording bit matched the previously observed state (or a duplicate sequence was ignored).
    case unchanged(isRecording: Bool)
}

/// Pure, deterministic edge-transition state machine for DJI Mic transmitter button presses.
///
/// The DJI Mic 3 reports recording/button state as a sticky bit (`pkt[23] & 0x10`) in its 1 Hz
/// telemetry frames (and pushes an immediate frame when pressed). This detector:
/// - Never fires a toggle on the first frame after connect or ``reset()`` (even if the mic is already recording).
/// - Emits ``DJIMicButtonTransition/toggled(isRecording:)`` on both `false -> true` and `true -> false` edges.
/// - Optionally suppresses duplicate BLE notification re-deliveries with an identical DUML sequence number.
public struct DJIMicButtonDetector: Equatable, Hashable, Sendable {
    /// Most recently observed recording state, or `nil` before a baseline is established.
    public private(set) var lastRecordingState: Bool?

    /// Most recently observed DUML sequence number, or `nil` before a baseline is established.
    public private(set) var lastSequence: UInt16?

    /// When `true` (default), a subsequent frame with the exact same `sequence` as ``lastSequence``
    /// is treated as a duplicate delivery and returns ``DJIMicButtonTransition/unchanged(isRecording:)``.
    public let ignoreDuplicateSequence: Bool

    /// Creates a new detector with no baseline.
    public init(ignoreDuplicateSequence: Bool = true) {
        self.ignoreDuplicateSequence = ignoreDuplicateSequence
    }

    /// Processes a validated ``DJIMicTelemetry`` frame and returns the edge-transition result.
    @discardableResult
    public mutating func process(_ telemetry: DJIMicTelemetry) -> DJIMicButtonTransition {
        guard let previousState = lastRecordingState else {
            lastRecordingState = telemetry.isRecording
            lastSequence = telemetry.sequence
            return .baseline(isRecording: telemetry.isRecording)
        }

        if ignoreDuplicateSequence, let previousSequence = lastSequence, telemetry.sequence == previousSequence {
            return .unchanged(isRecording: previousState)
        }

        lastSequence = telemetry.sequence
        if telemetry.isRecording != previousState {
            lastRecordingState = telemetry.isRecording
            return .toggled(isRecording: telemetry.isRecording)
        }

        return .unchanged(isRecording: previousState)
    }

    /// Parses raw BLE notification bytes as telemetry and feeds them to ``process(_:)``.
    ///
    /// If parsing fails (for example, on truncated MTU packets, non-telemetry DUML frames, or CRC errors),
    /// the error is rethrown and the detector's internal state remains unchanged.
    @discardableResult
    public mutating func processNotification(_ data: Data) throws -> DJIMicButtonTransition {
        let telemetry = try DJIMicTelemetry(data: data)
        return process(telemetry)
    }

    /// Clears the baseline state. Call on BLE disconnect so the next connection cleanly
    /// re-establishes a fresh baseline without firing a spurious button toggle.
    public mutating func reset() {
        lastRecordingState = nil
        lastSequence = nil
    }
}
