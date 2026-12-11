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
    private var monitor: DJIMicMonitor?
    private var cancellables: Set<AnyCancellable> = []
    private var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
    private var wasConnected = false
    #if DEBUG
    private var isMockDevicesMode: Bool {
        ProcessInfo.processInfo.environment["HERDR_MOCK_DJI_MIC"] == "devices"
    }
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
    #endif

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
            #if DEBUG
            if isMockDevicesMode {
                isScanning = false
                discoveredDevices = []
                connectedDevice = nil
                wasConnected = false
                connectionState = .idle
                return
            }
            #endif
            let activeMonitor = ensureMonitor()
            if let saved = preferences.savedDevice {
                activeMonitor.connectSaved(uuid: saved.id, name: saved.name)
            } else {
                activeMonitor.setEnabled(true)
            }
        } else {
            wasConnected = false
            lastButtonPressAt = nil
            handleHardwareDisconnect()
            monitor?.disconnect()
            monitor?.setEnabled(false)
            isScanning = false
            connectionState = .idle
            discoveredDevices = []
            connectedDevice = nil
        }
    }

    /// Starts foreground BLE discovery for nearby DJI Mic transmitters without erasing reconnect intent.
    func startScanning() {
        guard preferences.enabled else { return }
        #if DEBUG
        if isMockDevicesMode {
            isScanning = true
            discoveredDevices = Self.mockDevices
            if connectedDevice == nil {
                connectionState = .scanning
            }
            return
        }
        #endif
        ensureMonitor().startScanning()
    }

    /// Stops an active user-initiated discovery scan and resumes saved-device reconnect if needed.
    func stopScanning() {
        guard isScanning else { return }
        #if DEBUG
        if isMockDevicesMode {
            isScanning = false
            connectionState = connectedDevice.map { .connected($0) } ?? .idle
            return
        }
        #endif
        monitor?.stopScanning()
    }

    /// Connects to a discovered transmitter and saves it as the preferred DJI Mic.
    func selectDevice(_ device: DJIMicDevice) {
        guard preferences.enabled else { return }
        preferences.rememberDevice(id: device.id, name: device.name)
        preferences.save(to: defaults)
        #if DEBUG
        if isMockDevicesMode {
            isScanning = false
            connectedDevice = device
            wasConnected = true
            connectionState = .connected(device)
            return
        }
        #endif
        ensureMonitor().connect(to: device)
    }

    /// Forgets the saved transmitter, stops any hardware-started dictation, and disconnects the active peripheral.
    func forgetSavedDevice() {
        preferences.forgetDevice()
        preferences.save(to: defaults)
        wasConnected = false
        lastButtonPressAt = nil
        handleHardwareDisconnect()
        #if DEBUG
        if isMockDevicesMode {
            isScanning = false
            connectedDevice = nil
            connectionState = .idle
            return
        }
        #endif
        monitor?.disconnect()
    }

    // MARK: - App Lifecycle

    func handleScenePhase(_ phase: ScenePhase) {
        #if DEBUG
        if isMockDevicesMode { return }
        #endif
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
                ensureMonitor().connectSaved(uuid: saved.id, name: saved.name)
            }
        case .background:
            if preferences.shouldStopScanningOnBackground(isScanning: isScanning) {
                monitor?.stopScanning()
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

    private func ensureMonitor() -> DJIMicMonitor {
        if let monitor { return monitor }
        let created = DJIMicMonitor(autoReconnect: true, scanForAllServices: true)
        created.onButtonToggle = { [weak self] isRecording in
            self?.handleButtonToggle(isRecording: isRecording)
        }
        created.$isScanningForDevices
            .sink { [weak self] scanning in
                self?.isScanning = scanning
            }
            .store(in: &cancellables)
        created.$connectionState
            .sink { [weak self] state in
                guard let self else { return }
                let previouslyConnected = self.wasConnected
                self.wasConnected = state.isConnected
                self.connectionState = state
                if !state.isConnected {
                    self.lastButtonPressAt = nil
                    if previouslyConnected {
                        self.handleHardwareDisconnect()
                    }
                }
            }
            .store(in: &cancellables)
        created.$discoveredDevices
            .sink { [weak self] devices in
                self?.discoveredDevices = devices
            }
            .store(in: &cancellables)
        created.$connectedDevice
            .sink { [weak self] device in
                guard let self else { return }
                self.connectedDevice = device
                if let device,
                   self.preferences.enabled,
                   self.preferences.savedDevice?.id == device.id,
                   self.preferences.savedDevice?.name != device.name {
                    self.preferences.rememberDevice(id: device.id, name: device.name)
                    self.preferences.save(to: self.defaults)
                }
            }
            .store(in: &cancellables)
        self.monitor = created
        return created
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
