import Combine
import DJIMicKit
import Foundation
import HerdrKit
import SwiftUI

/// App-level bridge between `DJIMicKit.DJIMicMonitor` and the currently active `MicButton`.
///
/// Design invariants:
/// - **Off by default / lazy Bluetooth:** `DJIMicMonitor` is never created and `CBCentralManager`
///   is never initialized unless the user explicitly enables DJI Mic in Settings › Voice.
/// - **Edge-aware toggle routing:** forwards `.buttonToggled` transitions with their edge direction
///   (`0 -> 1` `.started` vs `1 -> 0` `.stopped`, never baseline connect) to the active voice composer.
/// - **Disconnect safety:** broadcasts `.hardwareLinkLost` on BLE disconnect, disable, or forget so
///   only hardware-started dictation sessions stop without interrupting touch-started sessions.
/// - **Orthogonal discovery vs reconnect:** tracks user-initiated discovery (`isScanning`) directly
///   from `DJIMicMonitor.isScanningForDevices` so scanning during `.reconnecting` can always be stopped
///   and cleanly resumes saved-device auto-reconnect.
@MainActor
final class DJIMicController: ObservableObject {
    static let shared = DJIMicController()

    @Published private(set) var preferences: DJIMicPreferences
    @Published private(set) var connectionState: DJIMicConnectionState = .idle
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var discoveredDevices: [DJIMicDevice] = []
    @Published private(set) var connectedDevice: DJIMicDevice?
    @Published private(set) var lastButtonPressAt: Date?

    private let defaults: UserDefaults
    private var driver: (any DJIMicBLEDriver)?
    private var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
    private var wasConnected = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.preferences = DJIMicPreferences.load(from: defaults)
    }

    var isEnabled: Bool { preferences.enabled }
    var savedDevice: DJIMicSavedDevice? { preferences.savedDevice }

    /// Preserves `.connected(device)` if a discovery scan was stopped while still connected.
    var effectiveConnectionState: DJIMicConnectionState {
        if case .idle = connectionState, let connectedDevice {
            return .connected(connectedDevice)
        }
        return connectionState
    }

    var canScan: Bool {
        guard isEnabled else { return false }
        switch effectiveConnectionState {
        case .unauthorized, .poweredOff, .bluetoothUnavailable:
            return false
        case .idle, .scanning, .connecting, .connected, .reconnecting:
            return true
        }
    }

    var activeDeviceName: String? {
        connectedDevice?.name ?? effectiveConnectionState.activeDevice?.name ?? preferences.savedDevice?.name
    }

    var statusLabel: String {
        switch effectiveConnectionState {
        case .connected:
            return "Connected"
        case .connecting:
            return "Connecting…"
        case .reconnecting:
            return "Reconnecting…"
        case .scanning:
            return "Scanning…"
        case .poweredOff:
            return "Bluetooth off"
        case .unauthorized:
            return "Bluetooth denied"
        case .bluetoothUnavailable:
            return "Bluetooth unavailable"
        case .idle:
            return "Not connected"
        }
    }

    var statusDot: StatusDot.Status {
        switch effectiveConnectionState {
        case .connected:
            return .done
        case .connecting, .reconnecting, .scanning:
            return .working
        case .poweredOff:
            return .waiting
        case .unauthorized, .bluetoothUnavailable:
            return .died
        case .idle:
            return .idle
        }
    }

    var statusPulsing: Bool {
        switch effectiveConnectionState {
        case .connecting, .reconnecting, .scanning:
            return true
        case .connected, .poweredOff, .unauthorized, .bluetoothUnavailable, .idle:
            return false
        }
    }

    // MARK: - User Actions

    /// Enables or disables DJI Mic BLE monitoring.
    /// Turning this off immediately stops any hardware-started dictation, disconnects, stops scanning,
    /// and releases `CBCentralManager`.
    func setEnabled(_ enabled: Bool) {
        guard preferences.enabled != enabled else { return }
        preferences.setEnabled(enabled)
        preferences.save(to: defaults)

        if enabled {
            let activeDriver = ensureDriver()
            if let saved = preferences.savedDevice {
                activeDriver.connectSaved(uuid: saved.id, name: saved.name)
            } else {
                activeDriver.setEnabled(true)
            }
        } else {
            wasConnected = false
            lastButtonPressAt = nil
            handleHardwareDisconnect()
            driver?.disconnect()
            driver?.setEnabled(false)
            isScanning = false
            connectionState = .idle
            discoveredDevices = []
            connectedDevice = nil
        }
    }

    /// Starts foreground BLE discovery for nearby DJI Mic transmitters without erasing reconnect intent.
    func startScanning() {
        guard preferences.enabled else { return }
        ensureDriver().startScanning()
    }

    /// Stops an active user-initiated discovery scan and resumes saved-device reconnect if needed.
    func stopScanning() {
        guard isScanning else { return }
        driver?.stopScanning()
    }

    /// Connects to a discovered transmitter and saves it as the preferred DJI Mic.
    func selectDevice(_ device: DJIMicDevice) {
        guard preferences.enabled else { return }
        preferences.rememberDevice(id: device.id, name: device.name)
        preferences.save(to: defaults)
        ensureDriver().connect(to: device)
    }

    /// Forgets the saved transmitter, stops any hardware-started dictation, and disconnects the active peripheral.
    func forgetSavedDevice() {
        preferences.forgetDevice()
        preferences.save(to: defaults)
        wasConnected = false
        lastButtonPressAt = nil
        handleHardwareDisconnect()
        driver?.disconnect()
    }

    // MARK: - App Lifecycle

    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            let alreadyActive: Bool
            switch effectiveConnectionState {
            case .connected, .connecting, .reconnecting:
                alreadyActive = true
            case .idle, .scanning, .poweredOff, .unauthorized, .bluetoothUnavailable:
                alreadyActive = false
            }
            if let saved = preferences.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: alreadyActive) {
                ensureDriver().connectSaved(uuid: saved.id, name: saved.name)
            }
        case .background:
            if preferences.shouldStopScanningOnBackground(isScanning: isScanning) {
                driver?.stopScanning()
            }
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Active Composer Registration

    func registerTarget(id: UUID, handler: @escaping (DJIMicTargetEvent) -> Void) {
        router.register(id: id, handler: handler)
    }

    func updateTargetHandler(id: UUID, handler: @escaping (DJIMicTargetEvent) -> Void) {
        router.updateHandler(id: id, handler: handler)
    }

    func unregisterTarget(id: UUID) {
        router.unregister(id: id)
    }

    // MARK: - Internals

    private func ensureDriver() -> any DJIMicBLEDriver {
        if let driver { return driver }

        let created: any DJIMicBLEDriver
        #if DEBUG
        if ProcessInfo.processInfo.environment["HERDR_MOCK_DJI_MIC"] == "devices" {
            created = MockDJIMicBLEDriver()
        } else {
            created = LiveDJIMicBLEDriver()
        }
        #else
        created = LiveDJIMicBLEDriver()
        #endif

        created.onButtonToggle = { [weak self] isRecording in
            self?.handleButtonToggle(isRecording: isRecording)
        }
        created.onScanningChanged = { [weak self] scanning in
            self?.isScanning = scanning
        }
        created.onConnectionStateChanged = { [weak self] state in
            self?.handleDriverConnectionState(state)
        }
        created.onDiscoveredDevicesChanged = { [weak self] devices in
            self?.discoveredDevices = devices
        }
        created.onConnectedDeviceChanged = { [weak self] device in
            self?.handleDriverConnectedDevice(device)
        }

        self.driver = created
        return created
    }

    private func handleDriverConnectionState(_ state: DJIMicConnectionState) {
        let previouslyConnected = wasConnected
        wasConnected = state.isConnected
        connectionState = state
        if !state.isConnected {
            lastButtonPressAt = nil
            if previouslyConnected {
                handleHardwareDisconnect()
            }
        }
    }

    private func handleDriverConnectedDevice(_ device: DJIMicDevice?) {
        connectedDevice = device
        if let device,
           preferences.enabled,
           preferences.savedDevice?.id == device.id,
           preferences.savedDevice?.name != device.name {
            preferences.rememberDevice(id: device.id, name: device.name)
            preferences.save(to: defaults)
        }
    }

    private func handleButtonToggle(isRecording: Bool) {
        guard preferences.enabled else { return }
        lastButtonPressAt = Date()
        _ = router.dispatchButtonPress(DJIMicButtonEdge(isRecording: isRecording))
    }

    private func handleHardwareDisconnect() {
        _ = router.dispatchHardwareLinkLost()
    }
}

// MARK: - BLE Driver Adapter

@MainActor
private protocol DJIMicBLEDriver: AnyObject {
    var onScanningChanged: ((Bool) -> Void)? { get set }
    var onConnectionStateChanged: ((DJIMicConnectionState) -> Void)? { get set }
    var onDiscoveredDevicesChanged: (([DJIMicDevice]) -> Void)? { get set }
    var onConnectedDeviceChanged: ((DJIMicDevice?) -> Void)? { get set }
    var onButtonToggle: ((Bool) -> Void)? { get set }

    func setEnabled(_ enabled: Bool)
    func startScanning()
    func stopScanning()
    func connect(to device: DJIMicDevice)
    func connectSaved(uuid: UUID, name: String)
    func disconnect()
}

@MainActor
private final class LiveDJIMicBLEDriver: DJIMicBLEDriver {
    var onScanningChanged: ((Bool) -> Void)?
    var onConnectionStateChanged: ((DJIMicConnectionState) -> Void)?
    var onDiscoveredDevicesChanged: (([DJIMicDevice]) -> Void)?
    var onConnectedDeviceChanged: ((DJIMicDevice?) -> Void)?
    var onButtonToggle: ((Bool) -> Void)?

    private let monitor: DJIMicMonitor
    private var cancellables: Set<AnyCancellable> = []

    init() {
        let monitor = DJIMicMonitor(autoReconnect: true, scanForAllServices: true)
        self.monitor = monitor
        monitor.onButtonToggle = { [weak self] isRecording in
            self?.onButtonToggle?(isRecording)
        }
        monitor.$isScanningForDevices
            .sink { [weak self] scanning in
                self?.onScanningChanged?(scanning)
            }
            .store(in: &cancellables)
        monitor.$connectionState
            .sink { [weak self] state in
                self?.onConnectionStateChanged?(state)
            }
            .store(in: &cancellables)
        monitor.$discoveredDevices
            .sink { [weak self] devices in
                self?.onDiscoveredDevicesChanged?(devices)
            }
            .store(in: &cancellables)
        monitor.$connectedDevice
            .sink { [weak self] device in
                self?.onConnectedDeviceChanged?(device)
            }
            .store(in: &cancellables)
    }

    func setEnabled(_ enabled: Bool) {
        monitor.setEnabled(enabled)
    }

    func startScanning() {
        monitor.startScanning()
    }

    func stopScanning() {
        monitor.stopScanning()
    }

    func connect(to device: DJIMicDevice) {
        monitor.connect(to: device)
    }

    func connectSaved(uuid: UUID, name: String) {
        monitor.connectSaved(uuid: uuid, name: name)
    }

    func disconnect() {
        monitor.disconnect()
    }
}

#if DEBUG
/// Lightweight simulated BLE driver for UI tests (`HERDR_MOCK_DJI_MIC=devices`).
/// Drives the real `DJIMicScanReconnectState` and feeds all transitions through `DJIMicController`'s
/// standard driver callbacks so the controller's state, preference, and disconnect handlers run identically.
@MainActor
private final class MockDJIMicBLEDriver: DJIMicBLEDriver {
    private static let mockDevices: [DJIMicDevice] = [
        DJIMicDevice(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555551")!,
            name: "DJI Mic 3 TX-f8a77d",
            rssi: -48
        ),
        DJIMicDevice(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555552")!,
            name: "DJI Mic 3 TX-a1c902",
            rssi: -64
        ),
    ]

    var onScanningChanged: ((Bool) -> Void)?
    var onConnectionStateChanged: ((DJIMicConnectionState) -> Void)?
    var onDiscoveredDevicesChanged: (([DJIMicDevice]) -> Void)?
    var onConnectedDeviceChanged: ((DJIMicDevice?) -> Void)?
    var onButtonToggle: ((Bool) -> Void)?

    private var coordinator = DJIMicScanReconnectState()
    private var discoveredDevices: [DJIMicDevice] = []

    func setEnabled(_ enabled: Bool) {
        if enabled {
            _ = coordinator.setEnabled(bluetoothAvailability: .poweredOn)
            discoveredDevices = []
        } else {
            coordinator.setDisabled()
            discoveredDevices = []
        }
        publish()
    }

    func startScanning() {
        _ = coordinator.startUserScan(bluetoothAvailability: .poweredOn)
        discoveredDevices = Self.mockDevices
        publish()
    }

    func stopScanning() {
        _ = coordinator.stopUserScan(bluetoothPoweredOn: true, autoReconnect: true)
        publish()
    }

    func connect(to device: DJIMicDevice) {
        _ = coordinator.beginConnect(
            to: device,
            isReconnect: false,
            peripheralCached: true,
            bluetoothAvailability: .poweredOn
        )
        coordinator.handlePeripheralConnected(device)
        coordinator.handleSubscribed(device)
        publish()
    }

    func connectSaved(uuid: UUID, name: String) {
        connect(to: DJIMicDevice(id: uuid, name: name))
    }

    func disconnect() {
        coordinator.disconnect(bluetoothAvailability: .poweredOn)
        publish()
    }

    private func publish() {
        onScanningChanged?(coordinator.isScanningForDevices)
        onDiscoveredDevicesChanged?(discoveredDevices)
        onConnectedDeviceChanged?(coordinator.connectedDevice)
        onConnectionStateChanged?(coordinator.connectionState)
    }
}
#endif
