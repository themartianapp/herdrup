#if canImport(Combine)
import Combine
#endif
#if canImport(CoreBluetooth)
import CoreBluetooth
#endif
import Foundation

#if canImport(CoreBluetooth)
extension DJIMicUUIDs {
    /// CoreBluetooth UUID for the DJI Mic primary telemetry service (`0xFFF0`).
    public static var serviceCBUUID: CBUUID {
        CBUUID(string: serviceShortUUIDString)
    }

    /// CoreBluetooth UUID for the DJI Mic DUML notify characteristic (`0xFFF4`).
    public static var notifyCharacteristicCBUUID: CBUUID {
        CBUUID(string: notifyCharacteristicShortUUIDString)
    }
}
#endif

/// A discovered BLE peripheral advertisement delivered by a ``DJIMicBLETransport``.
public struct DJIMicBLEAdvertisement: Equatable, Hashable, Sendable {
    public let id: UUID
    public let advertisedName: String?
    public let peripheralName: String?
    public let serviceUUIDs: [String]
    public let manufacturerData: Data?
    public let rssi: Int

    public init(
        id: UUID,
        advertisedName: String? = nil,
        peripheralName: String? = nil,
        serviceUUIDs: [String] = [],
        manufacturerData: Data? = nil,
        rssi: Int = 127
    ) {
        self.id = id
        self.advertisedName = advertisedName
        self.peripheralName = peripheralName
        self.serviceUUIDs = serviceUUIDs
        self.manufacturerData = manufacturerData
        self.rssi = rssi
    }
}

/// Main-actor callbacks emitted by a ``DJIMicBLETransport`` into ``DJIMicMonitor``.
@MainActor
public protocol DJIMicBLETransportDelegate: AnyObject {
    func transportDidUpdateAvailability(_ availability: DJIMicBluetoothAvailability)

    /// Delivers a discovered advertisement. Returns `true` if the monitor accepted the peripheral
    /// (DJI Mic or saved target) so the transport should retain its peripheral handle.
    @discardableResult
    func transportDidDiscover(_ advertisement: DJIMicBLEAdvertisement) -> Bool

    func transportDidConnect(peripheralID: UUID, peripheralName: String?)
    func transportDidSubscribe(peripheralID: UUID, peripheralName: String?)
    func transportDidFailToConnect(peripheralID: UUID)
    func transportDidDisconnect(peripheralID: UUID)
    func transportDidReceiveNotification(_ data: Data, from peripheralID: UUID)
}

/// Low-level BLE backend driven by ``DJIMicMonitor``'s state machine and effect handler.
///
/// The production backend on Apple platforms is ``CoreBluetoothDJIMicTransport``. Tests and UI
/// harnesses can inject a custom transport so they exercise ``DJIMicMonitor``'s real reducer,
/// scan/connect effects, advertisement filtering, and DUML notification pipeline end to end.
@MainActor
public protocol DJIMicBLETransport: AnyObject {
    var delegate: (any DJIMicBLETransportDelegate)? { get set }
    var availability: DJIMicBluetoothAvailability { get }

    /// Lazily initializes the underlying BLE stack (idempotent if already active).
    func activate()

    /// Stops scanning, cancels any active connection, clears cached handles, and releases the BLE stack.
    func deactivate()

    /// Stops scanning and clears cached handles without tearing down the central manager
    /// or issuing radio commands while Bluetooth is unavailable (`.poweredOff`, `.unauthorized`,
    /// `.unsupported`, `.resetting`).
    func resetSession()

    func startScan(scanForAllServices: Bool)
    func stopScan()
    func hasCachedPeripheral(id: UUID) -> Bool
    func connect(peripheralID: UUID)

    /// Cancels an active or in-flight connection.
    ///
    /// Returns `true` if the underlying BLE stack has an asynchronous cancellation in flight
    /// that will deliver `transportDidDisconnect(peripheralID:)` (or `transportDidFailToConnect`),
    /// or `false` if the peripheral was already disconnected / cancelled synchronously.
    @discardableResult
    func cancelConnection(peripheralID: UUID?) -> Bool
}

/// Main-actor BLE monitor for DJI Mic transmitters (DJI Mic 3 verified).
///
/// Design highlights:
/// - **Opt-in Bluetooth initialization:** `CBCentralManager` is never created in `init(...)`.
///   Apps can safely hold `DJIMicMonitor` as a `@StateObject` without triggering the iOS Bluetooth
///   permission prompt until the user enables the feature or starts scanning/connecting.
/// - **Zero pairing or handshake writes:** Connects via standard BLE GATT, discovers service `0xFFF0`
///   and characteristic `0xFFF4`, and enables notifications with `setNotifyValue(true, for:)`.
/// - **Orthogonal discovery vs reconnect:** Manual device discovery (`isScanningForDevices`) never erases
///   saved-device reconnect intent; stopping manual discovery cleanly resumes auto-reconnect.
/// - **Baseline-safe button detection:** Feeds validated telemetry frames into ``DJIMicButtonDetector``
///   and resets the detector on disconnect so initial connect and auto-reconnect never fire a false toggle.
@MainActor
public final class DJIMicMonitor {
    #if canImport(Combine)
    /// Current Bluetooth / connection lifecycle state.
    @Published public private(set) var connectionState: DJIMicConnectionState = .idle

    /// Whether a user-initiated foreground discovery scan is active (independent of saved-device reconnects).
    @Published public private(set) var isScanningForDevices: Bool = false

    /// DJI Mic peripherals discovered during the current or most recent scan.
    @Published public private(set) var discoveredDevices: [DJIMicDevice] = []

    /// Currently connected DJI Mic transmitter, once subscribed to `0xFFF4`.
    @Published public private(set) var connectedDevice: DJIMicDevice?

    /// Most recent validated telemetry frame received from the connected mic.
    @Published public private(set) var latestTelemetry: DJIMicTelemetry?

    /// Most recent validated device-info frame (`0x34`) received from the connected mic, if any.
    @Published public private(set) var latestDeviceInfo: DJIMicDeviceInfo?

    /// Whether monitoring is currently enabled. Setting this via ``setEnabled(_:)`` lazily starts or tears down Bluetooth.
    @Published public private(set) var isEnabled: Bool = false
    #else
    /// Current Bluetooth / connection lifecycle state.
    public private(set) var connectionState: DJIMicConnectionState = .idle

    /// Whether a user-initiated foreground discovery scan is active (independent of saved-device reconnects).
    public private(set) var isScanningForDevices: Bool = false

    /// DJI Mic peripherals discovered during the current or most recent scan.
    public private(set) var discoveredDevices: [DJIMicDevice] = []

    /// Currently connected DJI Mic transmitter, once subscribed to `0xFFF4`.
    public private(set) var connectedDevice: DJIMicDevice?

    /// Most recent validated telemetry frame received from the connected mic.
    public private(set) var latestTelemetry: DJIMicTelemetry?

    /// Most recent validated device-info frame (`0x34`) received from the connected mic, if any.
    public private(set) var latestDeviceInfo: DJIMicDeviceInfo?

    /// Whether monitoring is currently enabled. Setting this via ``setEnabled(_:)`` lazily starts or tears down Bluetooth.
    public private(set) var isEnabled: Bool = false
    #endif

    /// When `true` (default), unexpected disconnects automatically retry using exponential backoff.
    public var autoReconnect: Bool

    /// When `true` (default), foreground scanning passes `withServices: nil` so transmitters that omit
    /// `0xFFF0` from their primary advertising packet are still discovered by `"DJI Mic"` name or `0x08AA`
    /// manufacturer ID. Pass `false` if you need service-UUID-filtered scanning (for example, in background mode).
    public let scanForAllServices: Bool

    /// Optional closure invoked on the main actor whenever the mic's button toggle state changes.
    public var onButtonToggle: ((Bool) -> Void)?

    /// Multi-subscriber asynchronous stream of ``DJIMicEvent`` values.
    public var events: AsyncStream<DJIMicEvent> {
        let subscriberID = UUID()
        return AsyncStream { continuation in
            self.addSubscriber(subscriberID, continuation: continuation)
            continuation.onTermination = { @Sendable [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.removeSubscriber(subscriberID)
                }
            }
        }
    }

    private let transport: any DJIMicBLETransport
    private var activePeripheralID: UUID?
    private var pendingCancellationIDs: Set<UUID> = []
    private var deferredConnectID: UUID?
    private var coordinator = DJIMicScanReconnectState()
    private var detector: DJIMicButtonDetector
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var subscribers: [UUID: AsyncStream<DJIMicEvent>.Continuation] = [:]

    /// Test-injectable reconnect backoff sleep hook; defaults to `Task.sleep(for: .seconds(_:))`.
    internal var reconnectSleep: @MainActor (Int) async -> Bool = { seconds in
        do {
            try await Task.sleep(for: .seconds(seconds))
            return true
        } catch {
            return false
        }
    }

    /// Creates a monitor backed by `transport` without activating Bluetooth yet.
    public init(
        transport: any DJIMicBLETransport,
        autoReconnect: Bool = true,
        scanForAllServices: Bool = true,
        ignoreDuplicateSequence: Bool = true
    ) {
        self.transport = transport
        self.autoReconnect = autoReconnect
        self.scanForAllServices = scanForAllServices
        self.detector = DJIMicButtonDetector(ignoreDuplicateSequence: ignoreDuplicateSequence)
        self.transport.delegate = self
    }

    #if canImport(CoreBluetooth)
    /// Creates a monitor backed by CoreBluetooth without initializing `CBCentralManager`.
    ///
    /// Bluetooth is only initialized once ``setEnabled(_:)``, ``startScanning()``,
    /// ``connect(to:)``, or ``connectSaved(uuid:name:)`` is called.
    public convenience init(
        autoReconnect: Bool = true,
        scanForAllServices: Bool = true,
        ignoreDuplicateSequence: Bool = true
    ) {
        self.init(
            transport: CoreBluetoothDJIMicTransport(),
            autoReconnect: autoReconnect,
            scanForAllServices: scanForAllServices,
            ignoreDuplicateSequence: ignoreDuplicateSequence
        )
    }
    #endif

    /// Enables or disables Bluetooth monitoring.
    ///
    /// Passing `false` cancels any active scan, connection, or reconnect loop, resets the button
    /// detector baseline, and releases the underlying BLE stack.
    public func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !coordinator.isEnabled else { return }
            transport.activate()
            let effect = coordinator.setEnabled(bluetoothAvailability: transport.availability)
            publishCoordinatorState()
            applyBluetoothEffect(effect)
        } else {
            cancelReconnect()
            transport.deactivate()
            activePeripheralID = nil
            pendingCancellationIDs.removeAll()
            deferredConnectID = nil
            detector.reset()
            discoveredDevices.removeAll()
            coordinator.setDisabled()
            publishCoordinatorState()
        }
    }

    /// Starts user-initiated foreground discovery for nearby DJI Mic BLE transmitters.
    /// Preserves any saved reconnect target so stopping discovery cleanly resumes auto-reconnect.
    public func startScanning() {
        discoveredDevices.removeAll()
        transport.activate()
        let effect = coordinator.startUserScan(bluetoothAvailability: transport.availability)
        publishCoordinatorState()

        switch effect {
        case .none:
            break
        case .startBLEScan:
            startBLEScan()
        case .resetBluetoothSession:
            resetBluetoothSession()
        }
    }

    /// Stops an active user-initiated BLE discovery scan and resumes any explicit pending target scan or auto-reconnect.
    public func stopScanning() {
        let poweredOn = transport.availability == .poweredOn
        let effect = coordinator.stopUserScan(
            bluetoothPoweredOn: poweredOn,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()

        switch effect {
        case .noOp:
            break
        case .stopBLEScan:
            transport.stopScan()
        case .stopBLEScanAndResumeReconnect(let target):
            transport.stopScan()
            scheduleReconnect(for: target)
        case .stopBLEScanAndResumeTargetScan(let target):
            transport.stopScan()
            if transport.availability == .poweredOn {
                if transport.hasCachedPeripheral(id: target.id) {
                    beginConnect(to: target, isReconnect: false, preservesUserScan: false)
                } else {
                    startBLEScan()
                }
            }
        }
    }

    /// Connects to a discovered or previously saved ``DJIMicDevice`` and subscribes to `0xFFF4`.
    public func connect(to device: DJIMicDevice) {
        cancelReconnect()
        reconnectAttempt = 0
        transport.activate()
        beginConnect(to: device, isReconnect: false, preservesUserScan: false)
    }

    /// Connects to a previously paired/remembered DJI Mic by its peripheral UUID.
    ///
    /// Attempts direct retrieval of a cached peripheral first and automatically falls back to
    /// scanning if the peripheral is not currently cached.
    public func connectSaved(uuid: UUID, name: String = "DJI Mic") {
        connect(to: DJIMicDevice(id: uuid, name: name))
    }

    /// Disconnects from the active transmitter and cancels any pending discovery scan or auto-reconnect.
    public func disconnect() {
        cancelReconnect()
        reconnectAttempt = 0
        deferredConnectID = nil
        if transport.availability == .poweredOn {
            transport.stopScan()
            cancelActivePeripheralConnection()
        } else {
            transport.resetSession()
            activePeripheralID = nil
            pendingCancellationIDs.removeAll()
        }
        detector.reset()

        coordinator.disconnect(bluetoothAvailability: transport.availability)
        publishCoordinatorState()
    }

    // MARK: - Internal effect execution

    private func startBLEScan() {
        guard transport.availability == .poweredOn else { return }
        transport.startScan(scanForAllServices: scanForAllServices)
    }

    private func cancelActivePeripheralConnection() {
        guard let existing = activePeripheralID else { return }
        activePeripheralID = nil
        if deferredConnectID == existing {
            deferredConnectID = nil
        }
        pendingCancellationIDs.insert(existing)
        let hasPendingAsyncDisconnect = transport.cancelConnection(peripheralID: existing)
        if !hasPendingAsyncDisconnect {
            pendingCancellationIDs.remove(existing)
        }
    }

    private func connectOrDefer(peripheralID: UUID) {
        activePeripheralID = peripheralID
        if pendingCancellationIDs.contains(peripheralID) {
            deferredConnectID = peripheralID
        } else {
            deferredConnectID = nil
            transport.connect(peripheralID: peripheralID)
        }
    }

    private func consumePendingCancellationIfNeeded(for peripheralID: UUID) -> Bool {
        guard pendingCancellationIDs.remove(peripheralID) != nil else {
            return false
        }
        if deferredConnectID == peripheralID,
           activePeripheralID == peripheralID,
           coordinator.isEnabled,
           transport.availability == .poweredOn {
            deferredConnectID = nil
            if transport.hasCachedPeripheral(id: peripheralID) {
                transport.connect(peripheralID: peripheralID)
            } else if let target = coordinator.reconnectTarget, target.id == peripheralID {
                let isReconnect: Bool
                if case .reconnecting = coordinator.connectionState {
                    isReconnect = true
                } else {
                    isReconnect = false
                }
                beginConnect(
                    to: target,
                    isReconnect: isReconnect,
                    preservesUserScan: coordinator.isScanningForDevices
                )
            }
        }
        return true
    }

    @discardableResult
    private func beginConnect(
        to device: DJIMicDevice,
        isReconnect: Bool,
        preservesUserScan: Bool
    ) -> DJIMicScanReconnectState.ConnectEffect {
        let availability = transport.availability
        if let existing = activePeripheralID, existing != device.id {
            if availability == .poweredOn {
                cancelActivePeripheralConnection()
            } else {
                activePeripheralID = nil
                deferredConnectID = nil
            }
            detector.reset()
        }
        if let deferred = deferredConnectID, deferred != device.id {
            deferredConnectID = nil
        }

        let peripheralCached = (availability == .poweredOn) && transport.hasCachedPeripheral(id: device.id)

        let effect = coordinator.beginConnect(
            to: device,
            isReconnect: isReconnect,
            preservesUserScan: preservesUserScan,
            peripheralCached: peripheralCached,
            bluetoothAvailability: availability
        )
        publishCoordinatorState()

        switch effect {
        case .alreadyConnected(let stopBLEScan):
            if stopBLEScan {
                transport.stopScan()
            }
        case .waitForBluetoothPowerOn:
            deferredConnectID = nil
        case .connectDirect(let stopBLEScan):
            if stopBLEScan {
                transport.stopScan()
            }
            connectOrDefer(peripheralID: device.id)
        case .scanForTarget:
            deferredConnectID = nil
            startBLEScan()
        }
        return effect
    }

    private func scheduleReconnect(for target: DJIMicDevice) {
        cancelReconnect()
        guard coordinator.isEnabled, autoReconnect, coordinator.reconnectTarget?.id == target.id else {
            return
        }

        let delaySeconds = min(1 << min(reconnectAttempt, 5), 30)

        // The sleep is captured on its own: the monitor is resolved only once the delay is over,
        // so a pending timer never keeps a released monitor alive or lets it reconnect.
        let sleep = reconnectSleep
        reconnectTask = Task { @MainActor [weak self] in
            let completed = await sleep(delaySeconds)
            guard completed, !Task.isCancelled, let self else { return }
            // An attempt counts once its timer fires: a timer cancelled because the target was
            // found neither lengthens the backoff nor shifts the direct/scan alternation.
            self.reconnectAttempt += 1
            let preferScanFallback = self.reconnectAttempt.isMultiple(of: 2)
            guard self.transport.availability == .poweredOn else {
                return
            }

            let effect = self.coordinator.handleReconnectTimerFired(
                for: target.id,
                autoReconnect: self.autoReconnect,
                preferScanFallback: preferScanFallback
            )
            self.publishCoordinatorState()

            switch effect {
            case .ignore:
                return
            case .attemptDirectConnect(let currentTarget):
                self.beginConnect(to: currentTarget, isReconnect: true, preservesUserScan: false)
            case .startReconnectScanFallback:
                self.startBLEScan()
            }
            // A scan finds the target only if it advertises: keep the backoff running so the
            // next attempt still comes when it never does.
            if let waiting = self.coordinator.reconnectTargetAwaitingRetry(autoReconnect: self.autoReconnect) {
                self.scheduleReconnect(for: waiting)
            }
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func resetBluetoothSession() {
        cancelReconnect()
        transport.resetSession()
        activePeripheralID = nil
        pendingCancellationIDs.removeAll()
        deferredConnectID = nil
        detector.reset()
        discoveredDevices.removeAll()
    }

    private func applyBluetoothEffect(_ effect: DJIMicScanReconnectState.BluetoothEffect) {
        switch effect {
        case .none:
            break
        case .resetBluetoothSession:
            resetBluetoothSession()
        case .startDiscoveryScan:
            startBLEScan()
        case .startDiscoveryScanAndConnect(let device, let isReconnect):
            let connectEffect = beginConnect(
                to: device,
                isReconnect: isReconnect,
                preservesUserScan: true
            )
            if connectEffect != .scanForTarget {
                startBLEScan()
            }
        case .beginConnect(let device, let isReconnect):
            beginConnect(to: device, isReconnect: isReconnect, preservesUserScan: false)
        }
    }

    private func publishCoordinatorState() {
        if isEnabled != coordinator.isEnabled {
            isEnabled = coordinator.isEnabled
        }
        if isScanningForDevices != coordinator.isScanningForDevices {
            isScanningForDevices = coordinator.isScanningForDevices
        }
        if connectedDevice != coordinator.connectedDevice {
            connectedDevice = coordinator.connectedDevice
        }
        if connectionState != coordinator.connectionState {
            connectionState = coordinator.connectionState
            emit(.connectionChanged(connectionState))
        }
    }

    private func addSubscriber(_ id: UUID, continuation: AsyncStream<DJIMicEvent>.Continuation) {
        subscribers[id] = continuation
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func emit(_ event: DJIMicEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    private func deviceDescriptor(
        id: UUID,
        fallbackName: String? = nil,
        peripheralName: String? = nil,
        rssi: Int? = nil
    ) -> DJIMicDevice {
        let targetName = coordinator.reconnectTarget?.id == id ? coordinator.reconnectTarget?.name : nil
        let discoveredName = discoveredDevices.first(where: { $0.id == id })?.name
        let resolvedName = [fallbackName, peripheralName, targetName, discoveredName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "DJI Mic"
        return DJIMicDevice(id: id, name: resolvedName, rssi: rssi)
    }
}

#if canImport(Combine)
extension DJIMicMonitor: ObservableObject {}
#endif

// MARK: - Transport Delegate

extension DJIMicMonitor: DJIMicBLETransportDelegate {
    public func transportDidUpdateAvailability(_ availability: DJIMicBluetoothAvailability) {
        let effect = coordinator.bluetoothStateChanged(
            to: availability,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()
        applyBluetoothEffect(effect)
    }

    @discardableResult
    public func transportDidDiscover(_ advertisement: DJIMicBLEAdvertisement) -> Bool {
        let isSavedTarget = coordinator.reconnectTarget?.id == advertisement.id
        let effectiveName = advertisement.advertisedName ?? advertisement.peripheralName
        let matchesAdvertisement = DJIMicUUIDs.isDJIMicAdvertising(
            name: effectiveName,
            serviceUUIDs: advertisement.serviceUUIDs,
            manufacturerData: advertisement.manufacturerData
        )
        let matchesServiceScanFallback = !scanForAllServices && (
            DJIMicUUIDs.hasDJIManufacturerID(advertisement.manufacturerData)
                || DJIMicUUIDs.hasDJIMicName(effectiveName)
        )

        guard isSavedTarget || matchesAdvertisement || matchesServiceScanFallback else {
            return false
        }

        let normalizedRSSI: Int? = (advertisement.rssi == 127) ? nil : advertisement.rssi
        let device = deviceDescriptor(
            id: advertisement.id,
            fallbackName: advertisement.advertisedName,
            peripheralName: advertisement.peripheralName,
            rssi: normalizedRSSI
        )

        if let index = discoveredDevices.firstIndex(where: { $0.id == device.id }) {
            discoveredDevices[index] = device
        } else {
            discoveredDevices.append(device)
        }

        let effect = coordinator.handleDiscovered(device, autoReconnect: autoReconnect)
        publishCoordinatorState()

        if case .connectPeripheral(let stopBLEScan) = effect {
            cancelReconnect()
            if stopBLEScan {
                transport.stopScan()
            }
            connectOrDefer(peripheralID: device.id)
        }
        return true
    }

    public func transportDidConnect(peripheralID: UUID, peripheralName: String?) {
        guard peripheralID == activePeripheralID,
              !pendingCancellationIDs.contains(peripheralID) else {
            return
        }
        cancelReconnect()
        detector.reset()

        let device = deviceDescriptor(id: peripheralID, peripheralName: peripheralName)
        coordinator.handlePeripheralConnected(device)
        publishCoordinatorState()
    }

    public func transportDidSubscribe(peripheralID: UUID, peripheralName: String?) {
        guard peripheralID == activePeripheralID,
              !pendingCancellationIDs.contains(peripheralID) else {
            return
        }
        reconnectAttempt = 0
        cancelReconnect()
        let device = deviceDescriptor(id: peripheralID, peripheralName: peripheralName)
        coordinator.handleSubscribed(device)
        publishCoordinatorState()
    }

    public func transportDidFailToConnect(peripheralID: UUID) {
        if consumePendingCancellationIfNeeded(for: peripheralID) {
            return
        }
        guard peripheralID == activePeripheralID else { return }
        detector.reset()
        activePeripheralID = nil

        let effect = coordinator.handleDisconnectOrFailure(
            peripheralID: peripheralID,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()
        if case .scheduleReconnect(let target) = effect {
            scheduleReconnect(for: target)
        }
    }

    public func transportDidDisconnect(peripheralID: UUID) {
        if consumePendingCancellationIfNeeded(for: peripheralID) {
            return
        }
        let wasActive = peripheralID == activePeripheralID
            || peripheralID == coordinator.connectedDevice?.id
        guard wasActive else { return }

        detector.reset()
        activePeripheralID = nil

        let effect = coordinator.handleDisconnectOrFailure(
            peripheralID: peripheralID,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()
        if case .scheduleReconnect(let target) = effect {
            scheduleReconnect(for: target)
        }
    }

    public func transportDidReceiveNotification(_ data: Data, from peripheralID: UUID) {
        // Only the subscribed link is a data source: a target still connecting, or deferred
        // behind its own retiring link (same UUID), must not deliver that link's frames.
        guard peripheralID == activePeripheralID,
              coordinator.connectedDevice?.id == peripheralID,
              !pendingCancellationIDs.contains(peripheralID) else { return }

        switch DUMLPacket.parse(data) {
        case .success(.telemetry(let telemetry)):
            latestTelemetry = telemetry
            emit(.telemetry(telemetry))

            let transition = detector.process(telemetry)
            if case .toggled(let isRecording) = transition {
                emit(.buttonToggled(isRecording: isRecording, telemetry: telemetry))
                onButtonToggle?(isRecording)
            }
        case .success(.deviceInfo(let deviceInfo)):
            latestDeviceInfo = deviceInfo
        case .success(.other):
            break
        case .failure(.truncatedFrame(let expected, let actual)):
            emit(.truncatedMTU(expected: expected, actual: actual))
        case .failure:
            // Malformed or corrupted frames are ignored without disturbing detector baseline.
            break
        }
    }
}

#if canImport(CoreBluetooth)
// MARK: - CoreBluetooth Transport

/// Production CoreBluetooth implementation of ``DJIMicBLETransport``.
@MainActor
public final class CoreBluetoothDJIMicTransport: DJIMicBLETransport {
    public weak var delegate: (any DJIMicBLETransportDelegate)?

    public var availability: DJIMicBluetoothAvailability {
        centralManager.map { Self.availability(for: $0.state) } ?? .unknown
    }

    private var centralManager: CBCentralManager?
    private let delegateProxy = DelegateProxy()
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var cancellingPeripheralIDs: Set<UUID> = []
    private var deferredConnectPeripheralID: UUID?
    private let restoreIdentifier: String?

    /// - Parameter restoreIdentifier: When set, the central manager opts into CoreBluetooth state
    ///   preservation and restoration (`CBCentralManagerOptionRestoreIdentifierKey`), so iOS can
    ///   relaunch a terminated app in the background for its connected or pending peripheral. The
    ///   app must then recreate the transport with the same identifier at launch. Requires the
    ///   `bluetooth-central` background mode.
    public init(restoreIdentifier: String? = nil) {
        self.restoreIdentifier = restoreIdentifier
        self.delegateProxy.owner = self
    }

    public func activate() {
        _ = ensureCentralManager()
    }

    public func deactivate() {
        stopScan()
        _ = cancelConnection(peripheralID: nil)
        cancellingPeripheralIDs.removeAll()
        deferredConnectPeripheralID = nil
        peripheralsByID.removeAll()
        centralManager?.delegate = nil
        centralManager = nil
    }

    public func resetSession() {
        activePeripheral?.delegate = nil
        activePeripheral = nil
        cancellingPeripheralIDs.removeAll()
        deferredConnectPeripheralID = nil
        peripheralsByID.removeAll()
    }

    public func startScan(scanForAllServices: Bool) {
        guard let central = centralManager, central.state == .poweredOn else { return }
        let services: [CBUUID]? = scanForAllServices ? nil : [DJIMicUUIDs.serviceCBUUID]
        central.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    public func stopScan() {
        guard let central = centralManager, central.state == .poweredOn, central.isScanning else {
            return
        }
        central.stopScan()
    }

    public func hasCachedPeripheral(id: UUID) -> Bool {
        guard let central = centralManager, central.state == .poweredOn else { return false }
        return resolvePeripheral(for: id, using: central) != nil
    }

    public func connect(peripheralID: UUID) {
        guard let central = centralManager, central.state == .poweredOn else { return }
        if cancellingPeripheralIDs.contains(peripheralID) {
            deferredConnectPeripheralID = peripheralID
            activePeripheral = nil
            return
        }
        deferredConnectPeripheralID = nil
        guard let peripheral = resolvePeripheral(for: peripheralID, using: central) else {
            return
        }
        activePeripheral = peripheral
        peripheral.delegate = delegateProxy
        guard peripheral.state != .connected else {
            // A peripheral restored still connected (state restoration) reports no new
            // `didConnect`; continue from there on the next turn, outside the caller's effect.
            Task { @MainActor [weak self] in
                guard let self, let central = self.centralManager,
                      let active = self.activePeripheral, active.identifier == peripheralID,
                      active.state == .connected else { return }
                self.handleDidConnect(central, peripheral: active)
            }
            return
        }
        central.connect(peripheral, options: nil)
    }

    @discardableResult
    public func cancelConnection(peripheralID: UUID?) -> Bool {
        if let deferred = deferredConnectPeripheralID,
           peripheralID == nil || deferred == peripheralID {
            deferredConnectPeripheralID = nil
        }
        guard let peripheral = activePeripheral else {
            if let id = peripheralID, cancellingPeripheralIDs.contains(id) {
                return true
            }
            return false
        }
        guard peripheralID == nil || peripheral.identifier == peripheralID else {
            if let id = peripheralID, cancellingPeripheralIDs.contains(id) {
                return true
            }
            return false
        }
        let id = peripheral.identifier
        peripheral.delegate = nil
        activePeripheral = nil
        guard let central = centralManager, central.state == .poweredOn else {
            return false
        }
        switch peripheral.state {
        case .disconnected:
            return false
        case .connected, .connecting, .disconnecting:
            cancellingPeripheralIDs.insert(id)
            central.cancelPeripheralConnection(peripheral)
            return true
        @unknown default:
            cancellingPeripheralIDs.insert(id)
            central.cancelPeripheralConnection(peripheral)
            return true
        }
    }

    // MARK: - Internals

    private func ensureCentralManager() -> CBCentralManager {
        if let centralManager {
            return centralManager
        }
        let options: [String: Any]? = restoreIdentifier.map { [CBCentralManagerOptionRestoreIdentifierKey: $0] }
        let manager = CBCentralManager(delegate: delegateProxy, queue: .main, options: options)
        self.centralManager = manager
        return manager
    }

    private func resolvePeripheral(for id: UUID, using central: CBCentralManager) -> CBPeripheral? {
        if let retrieved = central.retrievePeripherals(withIdentifiers: [id]).first {
            peripheralsByID[id] = retrieved
            return retrieved
        }
        return peripheralsByID[id]
    }

    private static func availability(for state: CBManagerState) -> DJIMicBluetoothAvailability {
        switch state {
        case .poweredOn: return .poweredOn
        case .poweredOff: return .poweredOff
        case .unauthorized: return .unauthorized
        case .unsupported: return .unsupported
        case .resetting: return .resetting
        case .unknown: return .unknown
        @unknown default: return .unsupported
        }
    }

    // MARK: - Delegate handlers (main actor)

    /// iOS relaunched the app for a peripheral this manager had connected or was connecting to.
    /// Cache the handles so the monitor's saved-device connect finds them without a scan (which
    /// would find nothing in the background, where scans need a service filter).
    private func handleWillRestoreState(_ central: CBCentralManager, peripherals: [CBPeripheral]) {
        guard central === centralManager else { return }
        for peripheral in peripherals {
            peripheralsByID[peripheral.identifier] = peripheral
        }
    }

    private func handleDidUpdateState(_ central: CBCentralManager) {
        guard central === centralManager else { return }
        delegate?.transportDidUpdateAvailability(Self.availability(for: central.state))
    }

    private func handleDidDiscover(
        central: CBCentralManager,
        peripheral: CBPeripheral,
        advertisedName: String?,
        serviceUUIDs: [String],
        manufacturerData: Data?,
        rssi: Int
    ) {
        guard central === centralManager else { return }

        let alreadyCached = peripheralsByID[peripheral.identifier] != nil
        peripheralsByID[peripheral.identifier] = peripheral
        let advertisement = DJIMicBLEAdvertisement(
            id: peripheral.identifier,
            advertisedName: advertisedName,
            peripheralName: peripheral.name,
            serviceUUIDs: serviceUUIDs,
            manufacturerData: manufacturerData,
            rssi: rssi
        )
        let accepted = delegate?.transportDidDiscover(advertisement) ?? false
        if !accepted && !alreadyCached && activePeripheral?.identifier != peripheral.identifier {
            peripheralsByID.removeValue(forKey: peripheral.identifier)
        }
    }

    private func handleDidConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager,
              peripheral.identifier == activePeripheral?.identifier,
              !cancellingPeripheralIDs.contains(peripheral.identifier) else {
            return
        }
        peripheral.delegate = delegateProxy
        delegate?.transportDidConnect(peripheralID: peripheral.identifier, peripheralName: peripheral.name)
        peripheral.discoverServices([DJIMicUUIDs.serviceCBUUID])
    }

    private func cancelPeripheralIfPoweredOn(_ peripheral: CBPeripheral) {
        guard let central = centralManager, central.state == .poweredOn else { return }
        central.cancelPeripheralConnection(peripheral)
    }

    private func handleDidFailToConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager else { return }
        let id = peripheral.identifier
        if cancellingPeripheralIDs.remove(id) != nil {
            peripheral.delegate = nil
            let shouldDeferredConnect = (deferredConnectPeripheralID == id)
            if shouldDeferredConnect {
                deferredConnectPeripheralID = nil
            }
            delegate?.transportDidFailToConnect(peripheralID: id)
            if shouldDeferredConnect {
                connect(peripheralID: id)
            }
            return
        }
        guard id == activePeripheral?.identifier else { return }
        activePeripheral = nil
        delegate?.transportDidFailToConnect(peripheralID: id)
    }

    private func handleDidDisconnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager else { return }
        let id = peripheral.identifier
        if cancellingPeripheralIDs.remove(id) != nil {
            peripheral.delegate = nil
            let shouldDeferredConnect = (deferredConnectPeripheralID == id)
            if shouldDeferredConnect {
                deferredConnectPeripheralID = nil
            }
            delegate?.transportDidDisconnect(peripheralID: id)
            if shouldDeferredConnect {
                connect(peripheralID: id)
            }
            return
        }
        guard id == activePeripheral?.identifier else { return }
        peripheral.delegate = nil
        activePeripheral = nil
        delegate?.transportDidDisconnect(peripheralID: id)
    }

    private func handleDidDiscoverServices(_ peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        guard error == nil, let services = peripheral.services else {
            cancelPeripheralIfPoweredOn(peripheral)
            return
        }

        if let telemetryService = services.first(where: { $0.uuid == DJIMicUUIDs.serviceCBUUID }) {
            peripheral.discoverCharacteristics([DJIMicUUIDs.notifyCharacteristicCBUUID], for: telemetryService)
        } else {
            cancelPeripheralIfPoweredOn(peripheral)
        }
    }

    private func handleDidDiscoverCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        guard error == nil, let characteristics = service.characteristics else {
            cancelPeripheralIfPoweredOn(peripheral)
            return
        }

        if let notifyChar = characteristics.first(where: { $0.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID }) {
            if notifyChar.isNotifying {
                // Still subscribed from before a state restoration: no new notification-state callback.
                delegate?.transportDidSubscribe(peripheralID: peripheral.identifier, peripheralName: peripheral.name)
            } else {
                peripheral.setNotifyValue(true, for: notifyChar)
            }
        } else {
            cancelPeripheralIfPoweredOn(peripheral)
        }
    }

    private func handleDidUpdateNotificationState(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier,
              characteristic.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID else {
            return
        }
        guard error == nil, characteristic.isNotifying else {
            cancelPeripheralIfPoweredOn(peripheral)
            return
        }

        delegate?.transportDidSubscribe(peripheralID: peripheral.identifier, peripheralName: peripheral.name)
    }

    private func handleDidUpdateValue(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier,
              characteristic.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID,
              error == nil,
              let data = characteristic.value else {
            return
        }

        delegate?.transportDidReceiveNotification(data, from: peripheral.identifier)
    }

    // MARK: - Non-isolated CoreBluetooth delegate proxy

    /// Transfers main-queue-confined CoreBluetooth Objective-C objects across Swift 6's
    /// region-isolation boundary into `MainActor.assumeIsolated`. Safe because `CBCentralManager`
    /// is initialized with `queue: .main`, so CoreBluetooth invokes every delegate method
    /// synchronously on the main actor's executor.
    private struct MainQueueTransfer<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    /// Forwards synchronous main-queue CoreBluetooth callbacks into `@MainActor` ``CoreBluetoothDJIMicTransport``
    /// using `MainActor.assumeIsolated`, avoiding non-Sendable capture errors under Swift 6.
    private final class DelegateProxy: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
        weak var owner: CoreBluetoothDJIMicTransport?

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let centralBox = MainQueueTransfer(central)
            MainActor.assumeIsolated {
                owner?.handleDidUpdateState(centralBox.value)
            }
        }

        func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
            let centralBox = MainQueueTransfer(central)
            let peripheralsBox = MainQueueTransfer(dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [])
            MainActor.assumeIsolated {
                owner?.handleWillRestoreState(centralBox.value, peripherals: peripheralsBox.value)
            }
        }

        func centralManager(
            _ central: CBCentralManager,
            didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any],
            rssi RSSI: NSNumber
        ) {
            let centralBox = MainQueueTransfer(central)
            let peripheralBox = MainQueueTransfer(peripheral)
            let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
            let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? []
            let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
            let rssiValue = RSSI.intValue
            MainActor.assumeIsolated {
                owner?.handleDidDiscover(
                    central: centralBox.value,
                    peripheral: peripheralBox.value,
                    advertisedName: advertisedName,
                    serviceUUIDs: serviceUUIDs,
                    manufacturerData: manufacturerData,
                    rssi: rssiValue
                )
            }
        }

        func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
            let centralBox = MainQueueTransfer(central)
            let peripheralBox = MainQueueTransfer(peripheral)
            MainActor.assumeIsolated {
                owner?.handleDidConnect(centralBox.value, peripheral: peripheralBox.value)
            }
        }

        func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
            let centralBox = MainQueueTransfer(central)
            let peripheralBox = MainQueueTransfer(peripheral)
            MainActor.assumeIsolated {
                owner?.handleDidFailToConnect(centralBox.value, peripheral: peripheralBox.value)
            }
        }

        func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
            let centralBox = MainQueueTransfer(central)
            let peripheralBox = MainQueueTransfer(peripheral)
            MainActor.assumeIsolated {
                owner?.handleDidDisconnect(centralBox.value, peripheral: peripheralBox.value)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
            let peripheralBox = MainQueueTransfer(peripheral)
            MainActor.assumeIsolated {
                owner?.handleDidDiscoverServices(peripheralBox.value, error: error)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
            let peripheralBox = MainQueueTransfer(peripheral)
            let serviceBox = MainQueueTransfer(service)
            MainActor.assumeIsolated {
                owner?.handleDidDiscoverCharacteristics(peripheralBox.value, service: serviceBox.value, error: error)
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
            let peripheralBox = MainQueueTransfer(peripheral)
            let characteristicBox = MainQueueTransfer(characteristic)
            MainActor.assumeIsolated {
                owner?.handleDidUpdateNotificationState(
                    peripheralBox.value,
                    characteristic: characteristicBox.value,
                    error: error
                )
            }
        }

        func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
            let peripheralBox = MainQueueTransfer(peripheral)
            let characteristicBox = MainQueueTransfer(characteristic)
            MainActor.assumeIsolated {
                owner?.handleDidUpdateValue(
                    peripheralBox.value,
                    characteristic: characteristicBox.value,
                    error: error
                )
            }
        }
    }
}
#endif
