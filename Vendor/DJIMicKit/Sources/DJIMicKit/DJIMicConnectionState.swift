import Foundation

/// Connection lifecycle state reported by ``DJIMicMonitor``.
public enum DJIMicConnectionState: Equatable, Hashable, Sendable {
    /// Bluetooth LE hardware is unsupported or unavailable on this device.
    case bluetoothUnavailable

    /// The user has denied Bluetooth permission for this app.
    case unauthorized

    /// Bluetooth is currently powered off in system settings.
    case poweredOff

    /// Bluetooth is ready (or monitoring is disabled) and no scan or connection is active.
    case idle

    /// Actively scanning for DJI Mic BLE advertisements.
    case scanning

    /// Connecting to a discovered or saved DJI Mic and subscribing to `0xFFF4` notifications.
    case connecting(DJIMicDevice)

    /// Connected and receiving DUML telemetry notifications on `0xFFF4`.
    case connected(DJIMicDevice)

    /// Disconnected unexpectedly and waiting to reconnect to a previously connected DJI Mic.
    case reconnecting(DJIMicDevice)

    /// Returns `true` when the monitor is in the ``connected(_:)`` state.
    public var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }

    /// Returns the device associated with `.connecting`, `.connected`, or `.reconnecting`, if any.
    public var activeDevice: DJIMicDevice? {
        switch self {
        case .connecting(let device), .connected(let device), .reconnecting(let device):
            return device
        case .bluetoothUnavailable, .unauthorized, .poweredOff, .idle, .scanning:
            return nil
        }
    }
}
