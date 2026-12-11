#if canImport(CoreBluetooth)
import Combine
import CoreBluetooth
import Foundation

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

/// Main-actor CoreBluetooth monitor for DJI Mic transmitters (DJI Mic 3 verified).
///
/// Design highlights:
/// - **Opt-in Bluetooth initialization:** `CBCentralManager` is never created in ``init(autoReconnect:scanForAllServices:ignoreDuplicateSequence:)``.
///   Apps can safely hold `DJIMicMonitor` as a `@StateObject` without triggering the iOS Bluetooth
///   permission prompt until the user enables the feature or starts scanning/connecting.
/// - **Zero pairing or handshake writes:** Connects via standard BLE GATT, discovers service `0xFFF0`
///   and characteristic `0xFFF4`, and enables notifications with `setNotifyValue(true, for:)`.
/// - **Orthogonal discovery vs reconnect:** Manual device discovery (`isScanningForDevices`) never erases
///   saved-device reconnect intent; stopping manual discovery cleanly resumes auto-reconnect.
/// - **Baseline-safe button detection:** Feeds validated telemetry frames into ``DJIMicButtonDetector``
///   and resets the detector on disconnect so initial connect and auto-reconnect never fire a false toggle.
@MainActor
public final class DJIMicMonitor: ObservableObject {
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

    /// Whether monitoring is currently enabled. Setting this via ``setEnabled(_:)`` lazily starts or tears down CoreBluetooth.
    @Published public private(set) var isEnabled: Bool = false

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

    private var centralManager: CBCentralManager?
    private let delegateProxy = DelegateProxy()
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var coordinator = DJIMicScanReconnectState()
    private var detector: DJIMicButtonDetector
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0
    private var subscribers: [UUID: AsyncStream<DJIMicEvent>.Continuation] = [:]

    /// Creates a monitor without initializing `CBCentralManager`.
    ///
    /// Bluetooth is only initialized once ``setEnabled(_:)``, ``startScanning()``,
    /// ``connect(to:)``, or ``connectSaved(uuid:name:)`` is called.
    public init(
        autoReconnect: Bool = true,
        scanForAllServices: Bool = true,
        ignoreDuplicateSequence: Bool = true
    ) {
        self.autoReconnect = autoReconnect
        self.scanForAllServices = scanForAllServices
        self.detector = DJIMicButtonDetector(ignoreDuplicateSequence: ignoreDuplicateSequence)
        self.delegateProxy.owner = self
    }

    /// Enables or disables Bluetooth monitoring.
    ///
    /// Passing `false` cancels any active scan, connection, or reconnect loop, resets the button
    /// detector baseline, and releases `CBCentralManager`.
    public func setEnabled(_ enabled: Bool) {
        if enabled {
            guard !coordinator.isEnabled else { return }
            let central = ensureCentralManager()
            let effect = coordinator.setEnabled(bluetoothAvailability: Self.availability(for: central.state))
            publishCoordinatorState()
            applyBluetoothEffect(effect, using: central)
        } else {
            cancelReconnect()
            stopScanIfNeeded()
            if let peripheral = activePeripheral {
                peripheral.delegate = nil
                centralManager?.cancelPeripheralConnection(peripheral)
            }
            activePeripheral = nil
            detector.reset()
            peripheralsByID.removeAll()
            discoveredDevices.removeAll()
            centralManager?.delegate = nil
            centralManager = nil
            coordinator.setDisabled()
            publishCoordinatorState()
        }
    }

    /// Starts user-initiated foreground discovery for nearby DJI Mic BLE transmitters.
    /// Preserves any saved reconnect target so stopping discovery cleanly resumes auto-reconnect.
    public func startScanning() {
        discoveredDevices.removeAll()
        let central = ensureCentralManager()
        let effect = coordinator.startUserScan(bluetoothAvailability: Self.availability(for: central.state))
        publishCoordinatorState()

        switch effect {
        case .none:
            break
        case .startBLEScan:
            startBLEScan(using: central)
        case .cancelReconnect:
            cancelReconnect()
        case .resetBluetoothSession:
            resetBluetoothSession()
        }
    }

    /// Stops an active user-initiated BLE discovery scan and resumes auto-reconnect if a saved device is disconnected.
    public func stopScanning() {
        let poweredOn = centralManager?.state == .poweredOn
        let effect = coordinator.stopUserScan(
            bluetoothPoweredOn: poweredOn,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()

        switch effect {
        case .noOp:
            break
        case .stopBLEScan:
            stopScanIfNeeded()
        case .stopBLEScanAndResumeReconnect(let target):
            stopScanIfNeeded()
            scheduleReconnect(for: target)
        }
    }

    /// Connects to a discovered or previously saved ``DJIMicDevice`` and subscribes to `0xFFF4`.
    public func connect(to device: DJIMicDevice) {
        cancelReconnect()
        reconnectAttempt = 0
        let central = ensureCentralManager()
        beginConnect(to: device, using: central, isReconnect: false)
    }

    /// Connects to a previously paired/remembered DJI Mic by its CoreBluetooth peripheral UUID.
    ///
    /// Attempts direct retrieval via `CBCentralManager.retrievePeripherals(withIdentifiers:)` first
    /// and automatically falls back to scanning if the peripheral is not currently cached.
    public func connectSaved(uuid: UUID, name: String = "DJI Mic") {
        connect(to: DJIMicDevice(id: uuid, name: name))
    }

    /// Disconnects from the active transmitter and cancels any pending discovery scan or auto-reconnect.
    public func disconnect() {
        cancelReconnect()
        reconnectAttempt = 0
        stopScanIfNeeded()

        if let peripheral = activePeripheral {
            peripheral.delegate = nil
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        detector.reset()

        let availability = centralManager.map { Self.availability(for: $0.state) } ?? .poweredOn
        coordinator.disconnect(bluetoothAvailability: availability)
        publishCoordinatorState()
    }

    // MARK: - Internal CoreBluetooth lifecycle

    private func ensureCentralManager() -> CBCentralManager {
        if let centralManager {
            return centralManager
        }
        let manager = CBCentralManager(delegate: delegateProxy, queue: .main)
        self.centralManager = manager
        return manager
    }

    private func startBLEScan(using central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        let services: [CBUUID]? = scanForAllServices ? nil : [DJIMicUUIDs.serviceCBUUID]
        central.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    private func stopScanIfNeeded() {
        guard let central = centralManager, central.state == .poweredOn, central.isScanning else {
            return
        }
        central.stopScan()
    }

    private func resolvePeripheral(for id: UUID, using central: CBCentralManager) -> CBPeripheral? {
        if let retrieved = central.retrievePeripherals(withIdentifiers: [id]).first {
            peripheralsByID[id] = retrieved
            return retrieved
        }
        return peripheralsByID[id]
    }

    private func beginConnect(to device: DJIMicDevice, using central: CBCentralManager, isReconnect: Bool) {
        if let existing = activePeripheral, existing.identifier != device.id {
            existing.delegate = nil
            central.cancelPeripheralConnection(existing)
            activePeripheral = nil
            detector.reset()
        }

        let availability = Self.availability(for: central.state)
        let targetPeripheral: CBPeripheral? = (availability == .poweredOn)
            ? resolvePeripheral(for: device.id, using: central)
            : nil

        let effect = coordinator.beginConnect(
            to: device,
            isReconnect: isReconnect,
            peripheralCached: targetPeripheral != nil,
            bluetoothAvailability: availability
        )
        publishCoordinatorState()

        switch effect {
        case .waitForBluetoothPowerOn:
            break
        case .connectDirect(let stopBLEScan):
            if stopBLEScan {
                stopScanIfNeeded()
            }
            if let peripheral = targetPeripheral {
                activePeripheral = peripheral
                peripheral.delegate = delegateProxy
                central.connect(peripheral, options: nil)
            }
        case .scanForTarget:
            startBLEScan(using: central)
        }
    }

    private func scheduleReconnect(for target: DJIMicDevice) {
        cancelReconnect()
        guard coordinator.isEnabled, autoReconnect, coordinator.reconnectTarget?.id == target.id else {
            return
        }

        let delaySeconds = min(1 << min(reconnectAttempt, 5), 30)
        reconnectAttempt += 1
        let preferScanFallback = reconnectAttempt.isMultiple(of: 2)

        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            guard let central = self.centralManager, central.state == .poweredOn else {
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
                break
            case .attemptDirectConnect(let currentTarget):
                self.beginConnect(to: currentTarget, using: central, isReconnect: true)
            case .startReconnectScanFallback:
                self.startBLEScan(using: central)
            }
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func resetBluetoothSession() {
        cancelReconnect()
        stopScanIfNeeded()
        activePeripheral?.delegate = nil
        activePeripheral = nil
        detector.reset()
        peripheralsByID.removeAll()
        discoveredDevices.removeAll()
    }

    private func applyBluetoothEffect(_ effect: DJIMicScanReconnectState.BluetoothEffect, using central: CBCentralManager) {
        switch effect {
        case .none:
            break
        case .cancelReconnectAndStopScan:
            cancelReconnect()
            stopScanIfNeeded()
            activePeripheral?.delegate = nil
            activePeripheral = nil
            detector.reset()
        case .resetBluetoothSession:
            resetBluetoothSession()
        case .startDiscoveryScan:
            startBLEScan(using: central)
        case .startDiscoveryScanAndConnect(let device, let isReconnect):
            startBLEScan(using: central)
            beginConnect(to: device, using: central, isReconnect: isReconnect)
        case .beginConnect(let device, let isReconnect):
            beginConnect(to: device, using: central, isReconnect: isReconnect)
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

    private func deviceDescriptor(for peripheral: CBPeripheral, fallbackName: String? = nil, rssi: Int? = nil) -> DJIMicDevice {
        let targetName = coordinator.reconnectTarget?.id == peripheral.identifier ? coordinator.reconnectTarget?.name : nil
        let resolvedName = [fallbackName, peripheral.name, targetName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "DJI Mic"
        return DJIMicDevice(id: peripheral.identifier, name: resolvedName, rssi: rssi)
    }

    // MARK: - Delegate handlers (main actor)

    private func handleDidUpdateState(_ central: CBCentralManager) {
        guard central === centralManager else { return }
        let effect = coordinator.bluetoothStateChanged(
            to: Self.availability(for: central.state),
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()
        applyBluetoothEffect(effect, using: central)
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

        let isSavedTarget = coordinator.reconnectTarget?.id == peripheral.identifier
        let matchesAdvertisement = DJIMicUUIDs.isDJIMicAdvertising(
            name: advertisedName ?? peripheral.name,
            serviceUUIDs: serviceUUIDs,
            manufacturerData: manufacturerData
        )
        let matchesServiceScanFallback = !scanForAllServices && (
            DJIMicUUIDs.hasDJIManufacturerID(manufacturerData)
                || DJIMicUUIDs.hasDJIMicName(advertisedName ?? peripheral.name)
        )

        guard isSavedTarget || matchesAdvertisement || matchesServiceScanFallback else {
            return
        }

        peripheralsByID[peripheral.identifier] = peripheral
        let normalizedRSSI: Int? = (rssi == 127) ? nil : rssi
        let device = deviceDescriptor(for: peripheral, fallbackName: advertisedName, rssi: normalizedRSSI)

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
                stopScanIfNeeded()
            }
            activePeripheral = peripheral
            peripheral.delegate = delegateProxy
            central.connect(peripheral, options: nil)
        }
    }

    private func handleDidConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager, peripheral.identifier == activePeripheral?.identifier else { return }
        reconnectAttempt = 0
        cancelReconnect()
        detector.reset()

        let device = deviceDescriptor(for: peripheral)
        coordinator.handlePeripheralConnected(device)
        publishCoordinatorState()

        peripheral.delegate = delegateProxy
        peripheral.discoverServices([DJIMicUUIDs.serviceCBUUID])
    }

    private func handleDidFailToConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager, peripheral.identifier == activePeripheral?.identifier else { return }
        detector.reset()
        activePeripheral = nil

        let effect = coordinator.handleDisconnectOrFailure(
            peripheralID: peripheral.identifier,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()
        if case .scheduleReconnect(let target) = effect {
            scheduleReconnect(for: target)
        }
    }

    private func handleDidDisconnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager else { return }
        let wasActive = peripheral.identifier == activePeripheral?.identifier
            || peripheral.identifier == coordinator.connectedDevice?.id
        guard wasActive else { return }

        detector.reset()
        peripheral.delegate = nil
        activePeripheral = nil

        let effect = coordinator.handleDisconnectOrFailure(
            peripheralID: peripheral.identifier,
            autoReconnect: autoReconnect
        )
        publishCoordinatorState()
        if case .scheduleReconnect(let target) = effect {
            scheduleReconnect(for: target)
        }
    }

    private func handleDidDiscoverServices(_ peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        guard error == nil, let services = peripheral.services else {
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }

        if let telemetryService = services.first(where: { $0.uuid == DJIMicUUIDs.serviceCBUUID }) {
            peripheral.discoverCharacteristics([DJIMicUUIDs.notifyCharacteristicCBUUID], for: telemetryService)
        } else {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
    }

    private func handleDidDiscoverCharacteristics(_ peripheral: CBPeripheral, service: CBService, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier else { return }
        guard error == nil, let characteristics = service.characteristics else {
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }

        if let notifyChar = characteristics.first(where: { $0.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID }) {
            peripheral.setNotifyValue(true, for: notifyChar)
        } else {
            centralManager?.cancelPeripheralConnection(peripheral)
        }
    }

    private func handleDidUpdateNotificationState(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier,
              characteristic.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID else {
            return
        }
        guard error == nil, characteristic.isNotifying else {
            centralManager?.cancelPeripheralConnection(peripheral)
            return
        }

        let device = deviceDescriptor(for: peripheral)
        coordinator.handleSubscribed(device)
        publishCoordinatorState()
    }

    private func handleDidUpdateValue(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier,
              characteristic.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID,
              error == nil,
              let data = characteristic.value else {
            return
        }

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

    // MARK: - Non-isolated CoreBluetooth delegate proxy

    /// Transfers main-queue-confined CoreBluetooth Objective-C objects across Swift 6's
    /// region-isolation boundary into `MainActor.assumeIsolated`. Safe because `CBCentralManager`
    /// is initialized with `queue: .main`, so CoreBluetooth invokes every delegate method
    /// synchronously on the main actor's executor.
    private struct MainQueueTransfer<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    /// Forwards synchronous main-queue CoreBluetooth callbacks into `@MainActor` ``DJIMicMonitor``
    /// using `MainActor.assumeIsolated`, avoiding non-Sendable capture errors under Swift 6.
    private final class DelegateProxy: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
        weak var owner: DJIMicMonitor?

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let centralBox = MainQueueTransfer(central)
            MainActor.assumeIsolated {
                owner?.handleDidUpdateState(centralBox.value)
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
