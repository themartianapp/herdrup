import Foundation

/// Cross-platform Bluetooth adapter availability used by ``DJIMicScanReconnectState``.
public enum DJIMicBluetoothAvailability: Equatable, Hashable, Sendable {
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
    case transient
}

/// Pure, cross-platform state machine separating user-initiated BLE discovery (`isScanningForDevices`)
/// from saved-device connection / auto-reconnect intent (`reconnectTarget`).
///
/// Key invariants:
/// - Starting manual discovery (`startUserScan`) sets `isScanningForDevices = true` without erasing
///   `reconnectTarget`, so UI controls always know discovery is active and can stop it.
/// - Stopping manual discovery (`stopUserScan`) clears `isScanningForDevices = false`, stops the BLE
///   discovery scan, and resumes auto-reconnect if `reconnectTarget` is still disconnected.
/// - Discovering `reconnectTarget` while disconnected connects cleanly without dropping the user's
///   active discovery scan until they stop scanning or explicitly pick a device.
public struct DJIMicScanReconnectState: Equatable, Sendable {
    /// Result of requesting a manual user discovery scan.
    public struct StartScanEffect: Equatable, Sendable {
        public let cancelReconnectTimer: Bool
        public let startBLEScan: Bool
    }

    /// Result of stopping a manual user discovery scan.
    public enum StopScanEffect: Equatable, Sendable {
        case noOp
        case stopBLEScan
        case stopBLEScanAndResumeReconnect(DJIMicDevice)
    }

    /// Result of initiating a connection or reconnect to a target device.
    public enum ConnectEffect: Equatable, Sendable {
        case waitForBluetoothPowerOn
        case connectDirect(stopBLEScan: Bool)
        case scanForTarget
    }

    /// Result of handling a discovered DJI Mic peripheral advertisement.
    public enum DiscoveryEffect: Equatable, Sendable {
        case none
        case connectPeripheral(device: DJIMicDevice, isReconnect: Bool, stopBLEScan: Bool)
    }

    /// Result of handling a connection failure or unexpected disconnect.
    public enum DisconnectEffect: Equatable, Sendable {
        case idle
        case stayScanningForUser
        case scheduleReconnect(DJIMicDevice)
    }

    /// Result of handling a CoreBluetooth adapter state change.
    public enum BluetoothEffect: Equatable, Sendable {
        case none
        case cancelReconnectAndStopScan
        case startDiscoveryScan
        case beginConnect(device: DJIMicDevice, isReconnect: Bool)
    }

    /// Whether monitoring is enabled.
    public private(set) var isEnabled: Bool = false

    /// Whether a user-initiated foreground discovery scan is active (orthogonal to `reconnectTarget`).
    public private(set) var isScanningForDevices: Bool = false

    /// Saved target device for connection and auto-reconnect. Preserved across manual scans; cleared only by `disconnect()`.
    public private(set) var reconnectTarget: DJIMicDevice?

    /// Currently connected transmitter once subscribed to `0xFFF4`.
    public private(set) var connectedDevice: DJIMicDevice?

    /// Whether a direct peripheral connection / GATT discovery handshake is currently in flight.
    public private(set) var hasActiveConnectionAttempt: Bool = false

    /// Whether a BLE scan is currently running specifically as a fallback to locate `reconnectTarget`.
    public private(set) var isReconnectScanActive: Bool = false

    /// Whether an explicit `connect(to:)` was requested before Bluetooth reached `.poweredOn`.
    public private(set) var hasPendingInitialConnect: Bool = false

    /// Published high-level connection lifecycle state.
    public private(set) var connectionState: DJIMicConnectionState = .idle

    public init() {}

    /// Enables monitoring without starting a user scan.
    public mutating func setEnabled(bluetoothAvailability: DJIMicBluetoothAvailability) -> BluetoothEffect {
        guard !isEnabled else { return .none }
        isEnabled = true
        return bluetoothStateChanged(to: bluetoothAvailability, autoReconnect: true)
    }

    /// Disables monitoring, stopping any discovery scan or reconnect loop while preserving `reconnectTarget`.
    public mutating func setDisabled() {
        isEnabled = false
        isScanningForDevices = false
        isReconnectScanActive = false
        hasActiveConnectionAttempt = false
        hasPendingInitialConnect = false
        connectedDevice = nil
        connectionState = .idle
    }

    /// Starts a user-initiated discovery scan without erasing `reconnectTarget`.
    public mutating func startUserScan(bluetoothAvailability: DJIMicBluetoothAvailability) -> StartScanEffect {
        isEnabled = true
        isScanningForDevices = true
        isReconnectScanActive = false

        switch bluetoothAvailability {
        case .poweredOn:
            if let connected = connectedDevice {
                connectionState = .connected(connected)
            } else if case .reconnecting = connectionState {
                // Keep `.reconnecting(target)` visible while `isScanningForDevices == true` exposes Stop Scanning.
            } else if case .connecting = connectionState {
                // Keep `.connecting(target)` visible while `isScanningForDevices == true` exposes Stop Scanning.
            } else {
                connectionState = .scanning
            }
            return StartScanEffect(cancelReconnectTimer: true, startBLEScan: true)
        case .poweredOff:
            isScanningForDevices = false
            connectionState = .poweredOff
            return StartScanEffect(cancelReconnectTimer: true, startBLEScan: false)
        case .unauthorized:
            isScanningForDevices = false
            connectionState = .unauthorized
            return StartScanEffect(cancelReconnectTimer: true, startBLEScan: false)
        case .unsupported:
            isScanningForDevices = false
            connectionState = .bluetoothUnavailable
            return StartScanEffect(cancelReconnectTimer: true, startBLEScan: false)
        case .transient:
            return StartScanEffect(cancelReconnectTimer: true, startBLEScan: false)
        }
    }

    /// Stops an active user-initiated discovery scan and resumes auto-reconnect if a saved device is disconnected.
    public mutating func stopUserScan(
        bluetoothPoweredOn: Bool,
        autoReconnect: Bool
    ) -> StopScanEffect {
        guard isScanningForDevices else {
            return .noOp
        }

        isScanningForDevices = false
        isReconnectScanActive = false

        if let connected = connectedDevice {
            connectionState = .connected(connected)
            return .stopBLEScan
        }

        if hasActiveConnectionAttempt, let target = reconnectTarget {
            if case .connecting = connectionState {
                // Keep `.connecting`
            } else {
                connectionState = .reconnecting(target)
            }
            return .stopBLEScan
        }

        if isEnabled, autoReconnect, bluetoothPoweredOn, let target = reconnectTarget {
            connectionState = .reconnecting(target)
            return .stopBLEScanAndResumeReconnect(target)
        }

        if case .scanning = connectionState {
            connectionState = .idle
        }
        return .stopBLEScan
    }

    /// Initiates a connection or reconnect to `device`. Explicit connects stop manual discovery.
    public mutating func beginConnect(
        to device: DJIMicDevice,
        isReconnect: Bool,
        peripheralCached: Bool,
        bluetoothAvailability: DJIMicBluetoothAvailability
    ) -> ConnectEffect {
        if !isReconnect {
            isEnabled = true
            isScanningForDevices = false
        }
        if let connected = connectedDevice, connected.id != device.id {
            connectedDevice = nil
        }
        reconnectTarget = device

        guard bluetoothAvailability == .poweredOn else {
            hasActiveConnectionAttempt = false
            isReconnectScanActive = false
            hasPendingInitialConnect = !isReconnect
            applyUnavailableBluetoothState(bluetoothAvailability)
            return .waitForBluetoothPowerOn
        }

        hasPendingInitialConnect = false
        connectionState = isReconnect ? .reconnecting(device) : .connecting(device)

        if peripheralCached {
            isReconnectScanActive = false
            hasActiveConnectionAttempt = true
            return .connectDirect(stopBLEScan: !isScanningForDevices)
        } else {
            hasActiveConnectionAttempt = false
            isReconnectScanActive = true
            return .scanForTarget
        }
    }

    /// Prepares a reconnect fallback scan when periodic backoff alternates to scanning.
    public mutating func beginReconnectScanFallback(for target: DJIMicDevice) -> Bool {
        guard isEnabled, !isScanningForDevices, connectedDevice == nil, !hasActiveConnectionAttempt,
              reconnectTarget?.id == target.id else {
            return false
        }
        isReconnectScanActive = true
        connectionState = .reconnecting(target)
        return true
    }

    /// Processes a discovered DJI Mic peripheral advertisement.
    public mutating func handleDiscovered(
        _ device: DJIMicDevice,
        autoReconnect: Bool
    ) -> DiscoveryEffect {
        guard isEnabled,
              connectedDevice == nil,
              !hasActiveConnectionAttempt,
              let target = reconnectTarget,
              target.id == device.id else {
            return .none
        }

        if isReconnectScanActive {
            reconnectTarget = device
            isReconnectScanActive = false
            hasActiveConnectionAttempt = true
            let isReconnecting: Bool
            if case .reconnecting = connectionState {
                isReconnecting = true
            } else {
                isReconnecting = false
            }
            connectionState = isReconnecting ? .reconnecting(device) : .connecting(device)
            return .connectPeripheral(
                device: device,
                isReconnect: isReconnecting,
                stopBLEScan: !isScanningForDevices
            )
        }

        if isScanningForDevices, autoReconnect {
            // The saved device advertised while the user was manually scanning: reconnect it
            // without terminating the user's discovery scan.
            reconnectTarget = device
            hasActiveConnectionAttempt = true
            connectionState = .reconnecting(device)
            return .connectPeripheral(
                device: device,
                isReconnect: true,
                stopBLEScan: false
            )
        }

        return .none
    }

    /// Marks the GATT link as connected (still discovering services/characteristics).
    public mutating func handlePeripheralConnected(_ device: DJIMicDevice) {
        reconnectTarget = device
        hasActiveConnectionAttempt = true
        isReconnectScanActive = false
        hasPendingInitialConnect = false
    }

    /// Marks `0xFFF4` notifications active: the mic is fully connected.
    public mutating func handleSubscribed(_ device: DJIMicDevice) {
        reconnectTarget = device
        connectedDevice = device
        hasActiveConnectionAttempt = false
        isReconnectScanActive = false
        hasPendingInitialConnect = false
        connectionState = .connected(device)
    }

    /// Handles a failed connection attempt or unexpected BLE disconnect.
    public mutating func handleDisconnectOrFailure(
        peripheralID: UUID,
        autoReconnect: Bool
    ) -> DisconnectEffect {
        hasActiveConnectionAttempt = false
        isReconnectScanActive = false
        connectedDevice = nil

        if isEnabled, autoReconnect, let target = reconnectTarget, target.id == peripheralID {
            connectionState = .reconnecting(target)
            if isScanningForDevices {
                return .stayScanningForUser
            }
            return .scheduleReconnect(target)
        }

        connectionState = isScanningForDevices ? .scanning : .idle
        return .idle
    }

    /// Explicit user disconnect / forget: clears both manual discovery and saved reconnect intent.
    public mutating func disconnect(bluetoothAvailability: DJIMicBluetoothAvailability) {
        isScanningForDevices = false
        isReconnectScanActive = false
        reconnectTarget = nil
        hasActiveConnectionAttempt = false
        hasPendingInitialConnect = false
        connectedDevice = nil

        if bluetoothAvailability == .poweredOn || bluetoothAvailability == .transient {
            connectionState = .idle
        } else {
            applyUnavailableBluetoothState(bluetoothAvailability)
        }
    }

    /// Handles a CoreBluetooth adapter availability transition.
    public mutating func bluetoothStateChanged(
        to availability: DJIMicBluetoothAvailability,
        autoReconnect: Bool
    ) -> BluetoothEffect {
        switch availability {
        case .unsupported:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .bluetoothUnavailable
            return .cancelReconnectAndStopScan
        case .unauthorized:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .unauthorized
            return .cancelReconnectAndStopScan
        case .poweredOff:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .poweredOff
            return .cancelReconnectAndStopScan
        case .poweredOn:
            if isScanningForDevices {
                if connectedDevice == nil, reconnectTarget == nil {
                    connectionState = .scanning
                } else if connectedDevice == nil, let target = reconnectTarget {
                    connectionState = .reconnecting(target)
                }
                return .startDiscoveryScan
            }
            if isEnabled, let target = reconnectTarget, (hasPendingInitialConnect || autoReconnect) {
                let isReconnect = !hasPendingInitialConnect
                hasPendingInitialConnect = false
                return .beginConnect(device: target, isReconnect: isReconnect)
            }
            if connectedDevice == nil {
                connectionState = .idle
            }
            return .none
        case .transient:
            return .none
        }
    }

    private mutating func applyUnavailableBluetoothState(_ availability: DJIMicBluetoothAvailability) {
        switch availability {
        case .unsupported:
            connectionState = .bluetoothUnavailable
        case .unauthorized:
            connectionState = .unauthorized
        case .poweredOff:
            connectionState = .poweredOff
        case .poweredOn, .transient:
            break
        }
    }
}
