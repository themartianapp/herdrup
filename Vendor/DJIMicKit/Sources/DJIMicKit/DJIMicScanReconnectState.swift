import Foundation

/// Cross-platform Bluetooth adapter availability used by ``DJIMicScanReconnectState``.
public enum DJIMicBluetoothAvailability: Equatable, Hashable, Sendable {
    case poweredOn
    case poweredOff
    case unauthorized
    case unsupported
    case resetting
    case unknown
}

/// Pure, cross-platform state machine separating user-initiated BLE discovery (`isScanningForDevices`)
/// from saved-device connection / auto-reconnect intent (`reconnectTarget`).
///
/// Key invariants:
/// - Starting manual discovery (`startUserScan`) sets `isScanningForDevices = true` without erasing
///   `reconnectTarget` or cancelling active reconnect retries, so UI controls always know discovery
///   is active and can stop it while saved-device reconnects stay independent.
/// - Stopping manual discovery (`stopUserScan`) clears `isScanningForDevices = false`, stops the BLE
///   discovery scan, and resumes auto-reconnect if `reconnectTarget` is still disconnected.
/// - Unexpected disconnects or failed connects while `isScanningForDevices == true` still schedule
///   independent reconnect backoff retries via direct `retrievePeripherals` + `connect` without
///   relying on CoreBluetooth emitting a second coalesced `didDiscover` callback.
/// - CoreBluetooth `.resetting` retires any active connection and invalidates cached peripherals
///   while preserving `reconnectTarget` so `.poweredOn` can retrieve fresh handles.
public struct DJIMicScanReconnectState: Equatable, Sendable {
    /// Result of requesting a manual user discovery scan.
    public enum StartScanEffect: Equatable, Sendable {
        case none
        case startBLEScan
        case resetBluetoothSession
    }

    /// Result of stopping a manual user discovery scan.
    public enum StopScanEffect: Equatable, Sendable {
        case noOp
        case stopBLEScan
        case stopBLEScanAndResumeReconnect(DJIMicDevice)
        case stopBLEScanAndResumeTargetScan(DJIMicDevice)
    }

    /// Result of initiating a connection or reconnect to a target device.
    public enum ConnectEffect: Equatable, Sendable {
        case alreadyConnected(stopBLEScan: Bool)
        case waitForBluetoothPowerOn
        case connectDirect(stopBLEScan: Bool)
        case scanForTarget
    }

    /// Result of handling a discovered DJI Mic peripheral advertisement.
    public enum DiscoveryEffect: Equatable, Sendable {
        case none
        case connectPeripheral(stopBLEScan: Bool)
    }

    /// Result of handling a connection failure or unexpected disconnect.
    public enum DisconnectEffect: Equatable, Sendable {
        case idle
        case scheduleReconnect(DJIMicDevice)
    }

    /// Result of a scheduled reconnect backoff timer firing.
    public enum ReconnectTimerEffect: Equatable, Sendable {
        case ignore
        case attemptDirectConnect(DJIMicDevice)
        case startReconnectScanFallback
    }

    /// Result of handling a CoreBluetooth adapter state change.
    public enum BluetoothEffect: Equatable, Sendable {
        case none
        case resetBluetoothSession
        case startDiscoveryScan
        case startDiscoveryScanAndConnect(device: DJIMicDevice, isReconnect: Bool)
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

    /// Whether an explicit `connect(to:)` / `connectSaved(uuid:)` is still awaiting discovery or `.poweredOn`
    /// (independent of manual discovery scans and `autoReconnect`).
    public private(set) var hasPendingExplicitConnect: Bool = false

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
        hasPendingExplicitConnect = false
        connectedDevice = nil
        connectionState = .idle
    }

    /// Starts a user-initiated discovery scan without erasing `reconnectTarget` or cancelling active reconnect retries.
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
            return .startBLEScan
        case .poweredOff:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .poweredOff
            return .resetBluetoothSession
        case .unauthorized:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .unauthorized
            return .resetBluetoothSession
        case .unsupported:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .bluetoothUnavailable
            return .resetBluetoothSession
        case .resetting:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .bluetoothUnavailable
            return .resetBluetoothSession
        case .unknown:
            return .none
        }
    }

    /// Stops an active user-initiated discovery scan and resumes any explicit pending target scan or auto-reconnect.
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

        if isEnabled, bluetoothPoweredOn, hasPendingExplicitConnect, let target = reconnectTarget {
            isReconnectScanActive = true
            connectionState = .connecting(target)
            return .stopBLEScanAndResumeTargetScan(target)
        }

        if isEnabled, autoReconnect, bluetoothPoweredOn, let target = reconnectTarget {
            connectionState = .reconnecting(target)
            return .stopBLEScanAndResumeReconnect(target)
        }

        if case .scanning = connectionState {
            connectionState = .idle
        } else if case .connecting = connectionState {
            connectionState = .idle
        }
        return .stopBLEScan
    }

    /// Initiates a connection or reconnect to `device`.
    ///
    /// Explicit user device selections (`!isReconnect && !preservesUserScan`) stop manual discovery.
    /// Reselecting the already-connected subscribed device is idempotent: it keeps `.connected(device)`
    /// without issuing a redundant connect or dropping link state, while still stopping manual discovery
    /// if a scan was active.
    /// Replaying a pending saved-device connect on `.poweredOn` while manual discovery is active
    /// passes `preservesUserScan: true` so the requested discovery scan is not cancelled.
    public mutating func beginConnect(
        to device: DJIMicDevice,
        isReconnect: Bool,
        preservesUserScan: Bool = false,
        peripheralCached: Bool,
        bluetoothAvailability: DJIMicBluetoothAvailability
    ) -> ConnectEffect {
        if let connected = connectedDevice, connected.id == device.id, bluetoothAvailability == .poweredOn {
            let wasScanning = isScanningForDevices || isReconnectScanActive
            if !isReconnect {
                isEnabled = true
                if !preservesUserScan {
                    isScanningForDevices = false
                }
            }
            isReconnectScanActive = false
            hasPendingInitialConnect = false
            hasPendingExplicitConnect = false
            hasActiveConnectionAttempt = false
            reconnectTarget = connected
            connectionState = .connected(connected)
            return .alreadyConnected(stopBLEScan: wasScanning && !isScanningForDevices)
        }

        if !isReconnect {
            isEnabled = true
            if !preservesUserScan {
                isScanningForDevices = false
            }
        }
        if let connected = connectedDevice, connected.id != device.id {
            connectedDevice = nil
        }
        reconnectTarget = device

        guard bluetoothAvailability == .poweredOn else {
            hasActiveConnectionAttempt = false
            isReconnectScanActive = false
            hasPendingInitialConnect = !isReconnect
            hasPendingExplicitConnect = !isReconnect
            applyUnavailableBluetoothState(bluetoothAvailability)
            return .waitForBluetoothPowerOn
        }

        hasPendingInitialConnect = false
        connectionState = isReconnect ? .reconnecting(device) : .connecting(device)

        if peripheralCached {
            isReconnectScanActive = false
            hasPendingExplicitConnect = false
            hasActiveConnectionAttempt = true
            return .connectDirect(stopBLEScan: !isScanningForDevices)
        } else {
            hasActiveConnectionAttempt = false
            hasPendingExplicitConnect = !isReconnect
            isReconnectScanActive = !isScanningForDevices
            return .scanForTarget
        }
    }

    /// Handles a scheduled reconnect backoff timer firing.
    ///
    /// While `isScanningForDevices == true`, manual discovery remains open and retries still run
    /// directly via `retrievePeripherals` + `connect` so CoreBluetooth duplicate coalescing never
    /// strands the saved transmitter in `.reconnecting`.
    public mutating func handleReconnectTimerFired(
        for targetID: UUID,
        autoReconnect: Bool,
        preferScanFallback: Bool
    ) -> ReconnectTimerEffect {
        guard isEnabled,
              autoReconnect,
              connectedDevice == nil,
              !hasActiveConnectionAttempt,
              let target = reconnectTarget,
              target.id == targetID else {
            return .ignore
        }

        if !isScanningForDevices && preferScanFallback {
            isReconnectScanActive = true
            connectionState = .reconnecting(target)
            return .startReconnectScanFallback
        }

        return .attemptDirectConnect(target)
    }

    /// The saved target while a reconnect waits with no connection attempt in flight: only a scan
    /// can still find it, and a scan finds nothing that does not advertise, so the reconnect
    /// backoff must keep running. `nil` once connected, connecting, disabled, or given up.
    public func reconnectTargetAwaitingRetry(autoReconnect: Bool) -> DJIMicDevice? {
        guard isEnabled,
              autoReconnect,
              connectedDevice == nil,
              !hasActiveConnectionAttempt,
              case .reconnecting = connectionState,
              let target = reconnectTarget else {
            return nil
        }
        return target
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

        if isReconnectScanActive || hasPendingExplicitConnect {
            let wasExplicit = hasPendingExplicitConnect
            reconnectTarget = device
            isReconnectScanActive = false
            hasPendingExplicitConnect = false
            hasActiveConnectionAttempt = true
            let isReconnecting: Bool
            if wasExplicit {
                isReconnecting = false
            } else if case .reconnecting = connectionState {
                isReconnecting = true
            } else {
                isReconnecting = false
            }
            connectionState = isReconnecting ? .reconnecting(device) : .connecting(device)
            return .connectPeripheral(stopBLEScan: !isScanningForDevices)
        }

        if isScanningForDevices, autoReconnect {
            // The saved device advertised while the user was manually scanning: reconnect it
            // without terminating the user's discovery scan.
            reconnectTarget = device
            hasActiveConnectionAttempt = true
            connectionState = .reconnecting(device)
            return .connectPeripheral(stopBLEScan: false)
        }

        return .none
    }

    /// Marks the GATT link as connected (still discovering services/characteristics).
    public mutating func handlePeripheralConnected(_ device: DJIMicDevice) {
        reconnectTarget = device
        hasActiveConnectionAttempt = true
        isReconnectScanActive = false
        hasPendingInitialConnect = false
        hasPendingExplicitConnect = false
    }

    /// Marks `0xFFF4` notifications active: the mic is fully connected.
    public mutating func handleSubscribed(_ device: DJIMicDevice) {
        reconnectTarget = device
        connectedDevice = device
        hasActiveConnectionAttempt = false
        isReconnectScanActive = false
        hasPendingInitialConnect = false
        hasPendingExplicitConnect = false
        connectionState = .connected(device)
    }

    /// Handles a failed connection attempt or unexpected BLE disconnect.
    ///
    /// Always schedules saved-target reconnect backoff independently of `isScanningForDevices`,
    /// preserving any active manual discovery scan until the user stops it.
    public mutating func handleDisconnectOrFailure(
        peripheralID: UUID,
        autoReconnect: Bool
    ) -> DisconnectEffect {
        hasActiveConnectionAttempt = false
        isReconnectScanActive = false
        hasPendingExplicitConnect = false
        connectedDevice = nil

        if isEnabled, autoReconnect, let target = reconnectTarget, target.id == peripheralID {
            connectionState = .reconnecting(target)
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
        hasPendingExplicitConnect = false
        connectedDevice = nil

        if bluetoothAvailability == .poweredOn || bluetoothAvailability == .unknown {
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
            return .resetBluetoothSession
        case .unauthorized:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .unauthorized
            return .resetBluetoothSession
        case .poweredOff:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .poweredOff
            return .resetBluetoothSession
        case .resetting:
            isScanningForDevices = false
            isReconnectScanActive = false
            hasActiveConnectionAttempt = false
            connectedDevice = nil
            connectionState = .bluetoothUnavailable
            return .resetBluetoothSession
        case .poweredOn:
            let explicitPending = hasPendingInitialConnect || hasPendingExplicitConnect
            if isScanningForDevices {
                if connectedDevice == nil, let target = reconnectTarget, (explicitPending || autoReconnect) {
                    let isReconnect = !explicitPending
                    hasPendingInitialConnect = false
                    connectionState = isReconnect ? .reconnecting(target) : .connecting(target)
                    return .startDiscoveryScanAndConnect(device: target, isReconnect: isReconnect)
                }
                if connectedDevice == nil {
                    connectionState = .scanning
                }
                return .startDiscoveryScan
            }
            if isEnabled, let target = reconnectTarget, (explicitPending || autoReconnect) {
                let isReconnect = !explicitPending
                hasPendingInitialConnect = false
                return .beginConnect(device: target, isReconnect: isReconnect)
            }
            if connectedDevice == nil {
                connectionState = .idle
            }
            return .none
        case .unknown:
            return .none
        }
    }

    private mutating func applyUnavailableBluetoothState(_ availability: DJIMicBluetoothAvailability) {
        switch availability {
        case .unsupported, .resetting:
            connectionState = .bluetoothUnavailable
        case .unauthorized:
            connectionState = .unauthorized
        case .poweredOff:
            connectionState = .poweredOff
        case .poweredOn, .unknown:
            break
        }
    }
}
