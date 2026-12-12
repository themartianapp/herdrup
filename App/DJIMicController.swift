import Combine
import DJIMicKit
import Foundation
import HerdrKit
import SwiftUI
import UIKit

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
    private var lastDictationNotificationAt: Date?
    private var lastBackgroundConnectArmedAt: Date?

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

    /// Opt-in "Keep listening for DJI Mic in background": keeps a system connect request armed for
    /// the saved mic while HerdrUp is in the background, so a mic switched on or back in range
    /// reconnects and its presses post "Tap to dictate". Turning it on asks for notification
    /// permission (from the foreground, where the toggle lives) because that notification is the
    /// only way a background press can reach the user. Off, iOS no longer restores the mic's
    /// connection or relaunches HerdrUp for it (`DJIMicBluetoothRestoration`).
    func setBackgroundListening(_ on: Bool) {
        guard preferences.backgroundListening != on else { return }
        preferences.setBackgroundListening(on)
        preferences.save(to: defaults)
        lastBackgroundConnectArmedAt = nil
        if on { DJIBackgroundDictation.requestAuthorizationIfNeeded() }
        rebuildMonitor()
    }

    /// iOS relaunched HerdrUp in the background for the saved DJI Mic (CoreBluetooth state
    /// restoration, opted into with background listening). Recreates the monitor with the same
    /// restore identifier and reconnects, which picks up the restored peripheral without a scan.
    func resumeAfterBluetoothRestoration() {
        guard preferences.enabled, preferences.keepsListeningInBackground,
              let saved = preferences.savedDevice else { return }
        ensureMonitor().connectSaved(uuid: saved.id, name: saved.name)
    }

    /// Starts foreground BLE discovery for nearby DJI Mic transmitters without erasing reconnect intent.
    func startScanning() {
        guard preferences.enabled else { return }
        ensureMonitor().startScanning()
    }

    /// Stops an active user-initiated discovery scan and resumes saved-device reconnect if needed.
    func stopScanning() {
        guard isScanning else { return }
        monitor?.stopScanning()
    }

    /// Connects to a discovered transmitter and saves it as the preferred DJI Mic.
    func selectDevice(_ device: DJIMicDevice) {
        guard preferences.enabled else { return }
        preferences.rememberDevice(id: device.id, name: device.name)
        preferences.save(to: defaults)
        ensureMonitor().connect(to: device)
    }

    /// Forgets the saved transmitter, stops any hardware-started dictation, and disconnects the active peripheral.
    func forgetSavedDevice() {
        preferences.forgetDevice()
        preferences.save(to: defaults)
        wasConnected = false
        lastButtonPressAt = nil
        handleHardwareDisconnect()
        monitor?.disconnect()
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
            DJIBackgroundDictation.removeDelivered()
            lastBackgroundConnectArmedAt = nil
            if let saved = preferences.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: alreadyActive) {
                ensureMonitor().connectSaved(uuid: saved.id, name: saved.name)
            }
        case .background:
            if preferences.shouldStopScanningOnBackground(isScanning: isScanning) {
                monitor?.stopScanning()
            }
            applyBackgroundLinkPolicy(activity: .background)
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

    /// Hands a start request (notification tap, App Intent) to the composer on screen as a
    /// button press. Returns `false` when no composer is registered.
    @discardableResult
    func dispatchStartToActiveComposer() -> Bool {
        router.dispatchButtonPress(.started)
    }

    var hasActiveComposer: Bool { router.activeTargetID != nil }

    // MARK: - Internals

    private func ensureMonitor() -> DJIMicMonitor {
        if let monitor { return monitor }

        let created: DJIMicMonitor
        #if DEBUG
        if ProcessInfo.processInfo.environment["HERDR_MOCK_DJI_MIC"] == "devices" {
            created = DJIMicMonitor(
                transport: MockDJIMicBLETransport(),
                autoReconnect: true,
                scanForAllServices: true
            )
        } else {
            created = Self.makeRestorableMonitor(preferences)
        }
        #else
        created = Self.makeRestorableMonitor(preferences)
        #endif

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
                self?.handleMonitorConnectionState(state)
            }
            .store(in: &cancellables)
        created.$discoveredDevices
            .sink { [weak self] devices in
                self?.discoveredDevices = devices
            }
            .store(in: &cancellables)
        created.$connectedDevice
            .sink { [weak self] device in
                self?.handleMonitorConnectedDevice(device)
            }
            .store(in: &cancellables)

        self.monitor = created
        return created
    }

    /// The restore identifier is fixed when the central manager is created, so it is chosen
    /// from the background-listening preference here and a change rebuilds the monitor.
    private static func makeRestorableMonitor(_ preferences: DJIMicPreferences) -> DJIMicMonitor {
        DJIMicMonitor(
            transport: CoreBluetoothDJIMicTransport(
                restoreIdentifier: DJIMicBluetoothRestoration.identifier(for: preferences)
            ),
            autoReconnect: true,
            scanForAllServices: true
        )
    }

    /// Replaces the monitor (and its central manager) after the restoration preference changed,
    /// reconnecting the saved mic when monitoring is on.
    private func rebuildMonitor() {
        guard let old = monitor else { return }
        cancellables.removeAll()
        old.onButtonToggle = nil
        old.disconnect()
        old.setEnabled(false)
        monitor = nil
        wasConnected = false
        lastButtonPressAt = nil
        handleHardwareDisconnect()
        guard preferences.enabled else { return }
        let rebuilt = ensureMonitor()
        if let saved = preferences.savedDevice {
            rebuilt.connectSaved(uuid: saved.id, name: saved.name)
        } else {
            rebuilt.setEnabled(true)
        }
    }

    private static var appActivity: DJIMicAppActivity {
        switch UIApplication.shared.applicationState {
        case .active: return .active
        case .inactive: return .inactive
        case .background: return .background
        @unknown default: return .background
        }
    }

    /// While in the background, keeps (keep-listening on) or pauses (off) reconnects to the saved
    /// mic; the monitor's own backoff timer cannot fire while iOS keeps the app suspended.
    private func applyBackgroundLinkPolicy(activity: DJIMicAppActivity) {
        guard preferences.enabled, let monitor else { return }
        let link: DJIMicLinkStatus
        switch effectiveConnectionState {
        case .connected: link = .connected
        case .connecting: link = .connecting
        case .reconnecting: link = .waitingToRetry
        case .idle, .scanning, .poweredOff, .unauthorized, .bluetoothUnavailable: link = .disconnected
        }
        let now = Date()
        switch DJIMicBackgroundLinkPolicy.action(
            activity: activity,
            keepListening: preferences.keepsListeningInBackground,
            hasSavedDevice: preferences.savedDevice != nil,
            link: link,
            lastArmedAt: lastBackgroundConnectArmedAt,
            now: now
        ) {
        case .none:
            break
        case .armPendingConnect:
            guard let saved = preferences.savedDevice else { return }
            lastBackgroundConnectArmedAt = now
            monitor.connectSaved(uuid: saved.id, name: saved.name)
        case .pauseUntilForeground:
            monitor.disconnect()
        }
    }

    private func handleMonitorConnectionState(_ state: DJIMicConnectionState) {
        let previouslyConnected = wasConnected
        wasConnected = state.isConnected
        connectionState = state
        if !state.isConnected {
            lastButtonPressAt = nil
            if previouslyConnected {
                handleHardwareDisconnect()
            }
        }
        let activity = Self.appActivity
        if activity == .background {
            applyBackgroundLinkPolicy(activity: activity)
        }
    }

    private func handleMonitorConnectedDevice(_ device: DJIMicDevice?) {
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
        let edge = DJIMicButtonEdge(isRecording: isRecording)
        let now = Date()
        switch DJIBackgroundPressPolicy.decide(edge: edge, activity: Self.appActivity,
                                               keepListening: preferences.keepsListeningInBackground,
                                               lastPostedAt: lastDictationNotificationAt, now: now) {
        case .routeInApp:
            break
        case .postNotification:
            lastDictationNotificationAt = now
            DJIBackgroundDictation.post()
            return
        case .skip:
            return
        }
        let commands = VoiceCommandCenter.shared
        // A running command capture owns both edges, even if a composer mounted meanwhile
        // (the capture opened its agent); otherwise the active composer goes first and a press
        // no composer takes starts a command capture, so the button works on every screen.
        if commands.isCapturing {
            commands.handleButtonPress(edge)
        } else if !router.dispatchButtonPress(edge) {
            commands.handleButtonPress(edge)
        }
    }

    private func handleHardwareDisconnect() {
        _ = router.dispatchHardwareLinkLost()
        VoiceCommandCenter.shared.handleHardwareLinkLost()
    }
}

#if DEBUG
/// Simulated `DJIMicBLETransport` for UI tests (`HERDR_MOCK_DJI_MIC=devices`).
///
/// Sits strictly below `DJIMicMonitor`'s shared state machine and effect executor:
/// - Does nothing on `init` or `activate()` (never emits advertisements until `DJIMicMonitor` calls `startScan`).
/// - Feeds raw BLE advertisements through `DJIMicMonitor.transportDidDiscover(_:)` so real advertisement
///   filtering and reducer transitions run identically to CoreBluetooth.
/// - Connects and subscribes only when `DJIMicMonitor` executes `connect(peripheralID:)`.
@MainActor
private final class MockDJIMicBLETransport: DJIMicBLETransport {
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

    weak var delegate: (any DJIMicBLETransportDelegate)?
    private(set) var availability: DJIMicBluetoothAvailability = .unknown
    private var isScanning = false
    private var connectedPeripheralID: UUID?

    func activate() {
        availability = .poweredOn
    }

    func deactivate() {
        isScanning = false
        connectedPeripheralID = nil
        availability = .unknown
    }

    func resetSession() {
        isScanning = false
        connectedPeripheralID = nil
    }

    func startScan(scanForAllServices: Bool) {
        guard availability == .poweredOn else { return }
        isScanning = true
        for device in Self.mockDevices {
            guard isScanning else { break }
            _ = delegate?.transportDidDiscover(
                DJIMicBLEAdvertisement(
                    id: device.id,
                    advertisedName: device.name,
                    peripheralName: device.name,
                    serviceUUIDs: [DJIMicUUIDs.serviceShortUUIDString],
                    manufacturerData: nil,
                    rssi: device.rssi ?? 127
                )
            )
        }
    }

    func stopScan() {
        isScanning = false
    }

    func hasCachedPeripheral(id: UUID) -> Bool {
        guard availability == .poweredOn else { return false }
        return Self.mockDevices.contains(where: { $0.id == id })
    }

    func connect(peripheralID: UUID) {
        guard availability == .poweredOn,
              let device = Self.mockDevices.first(where: { $0.id == peripheralID }) else {
            return
        }
        connectedPeripheralID = peripheralID
        delegate?.transportDidConnect(peripheralID: device.id, peripheralName: device.name)
        delegate?.transportDidSubscribe(peripheralID: device.id, peripheralName: device.name)
    }

    @discardableResult
    func cancelConnection(peripheralID: UUID?) -> Bool {
        if peripheralID == nil || connectedPeripheralID == peripheralID {
            connectedPeripheralID = nil
        }
        return false
    }
}
#endif
