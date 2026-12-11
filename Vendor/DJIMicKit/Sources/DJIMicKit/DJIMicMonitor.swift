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
/// - **Baseline-safe button detection:** Feeds validated telemetry frames into ``DJIMicButtonDetector``
///   and resets the detector on disconnect so initial connect and auto-reconnect never fire a false toggle.
@MainActor
public final class DJIMicMonitor: ObservableObject {
    /// Current Bluetooth / connection lifecycle state.
    @Published public private(set) var connectionState: DJIMicConnectionState = .idle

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

    private enum PendingAction: Equatable {
        case scan
        case connect(DJIMicDevice)
    }

    private var centralManager: CBCentralManager?
    private let delegateProxy = DelegateProxy()
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var savedTarget: DJIMicDevice?
    private var pendingAction: PendingAction?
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
            guard !isEnabled else { return }
            isEnabled = true
            let central = ensureCentralManager()
            if central.state == .poweredOn {
                if let target = savedTarget {
                    beginConnect(to: target, using: central, isReconnect: false)
                } else {
                    updateConnectionState(.idle)
                }
            } else {
                syncState(for: central.state)
            }
        } else {
            isEnabled = false
            cancelReconnect()
            pendingAction = nil
            stopScanIfNeeded()
            if let peripheral = activePeripheral {
                peripheral.delegate = nil
                centralManager?.cancelPeripheralConnection(peripheral)
            }
            activePeripheral = nil
            connectedDevice = nil
            detector.reset()
            peripheralsByID.removeAll()
            discoveredDevices.removeAll()
            centralManager?.delegate = nil
            centralManager = nil
            updateConnectionState(.idle)
        }
    }

    /// Starts scanning for nearby DJI Mic BLE transmitters.
    public func startScanning() {
        isEnabled = true
        cancelReconnect()
        discoveredDevices.removeAll()
        pendingAction = .scan

        let central = ensureCentralManager()
        if central.state == .poweredOn {
            beginScan(using: central)
        } else {
            syncState(for: central.state)
        }
    }

    /// Stops an active BLE scan.
    public func stopScanning() {
        if case .scan = pendingAction {
            pendingAction = nil
        }
        stopScanIfNeeded()
        if case .scanning = connectionState {
            updateConnectionState(.idle)
        }
    }

    /// Connects to a discovered or previously saved ``DJIMicDevice`` and subscribes to `0xFFF4`.
    public func connect(to device: DJIMicDevice) {
        isEnabled = true
        cancelReconnect()
        reconnectAttempt = 0
        savedTarget = device
        pendingAction = .connect(device)

        let central = ensureCentralManager()
        if central.state == .poweredOn {
            beginConnect(to: device, using: central, isReconnect: false)
        } else {
            syncState(for: central.state)
        }
    }

    /// Connects to a previously paired/remembered DJI Mic by its CoreBluetooth peripheral UUID.
    ///
    /// Attempts direct retrieval via `CBCentralManager.retrievePeripherals(withIdentifiers:)` first
    /// and automatically falls back to scanning if the peripheral is not currently cached.
    public func connectSaved(uuid: UUID, name: String = "DJI Mic") {
        connect(to: DJIMicDevice(id: uuid, name: name))
    }

    /// Disconnects from the active transmitter and cancels any pending auto-reconnect.
    public func disconnect() {
        cancelReconnect()
        savedTarget = nil
        pendingAction = nil
        reconnectAttempt = 0
        stopScanIfNeeded()

        if let peripheral = activePeripheral {
            peripheral.delegate = nil
            centralManager?.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        connectedDevice = nil
        detector.reset()

        if let state = centralManager?.state, state != .poweredOn {
            syncState(for: state)
        } else {
            updateConnectionState(.idle)
        }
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

    private func beginScan(using central: CBCentralManager) {
        let services: [CBUUID]? = scanForAllServices ? nil : [DJIMicUUIDs.serviceCBUUID]
        central.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        if case .reconnecting = connectionState {
            // Preserve .reconnecting state during scan fallback for a saved target.
        } else {
            updateConnectionState(.scanning)
        }
    }

    private func stopScanIfNeeded() {
        guard let central = centralManager, central.state == .poweredOn, central.isScanning else {
            return
        }
        central.stopScan()
    }

    private func beginConnect(to device: DJIMicDevice, using central: CBCentralManager, isReconnect: Bool) {
        stopScanIfNeeded()

        if let existing = activePeripheral, existing.identifier != device.id {
            existing.delegate = nil
            central.cancelPeripheralConnection(existing)
            activePeripheral = nil
            connectedDevice = nil
            detector.reset()
        }

        let targetPeripheral: CBPeripheral?
        if let cached = peripheralsByID[device.id] {
            targetPeripheral = cached
        } else if let retrieved = central.retrievePeripherals(withIdentifiers: [device.id]).first {
            peripheralsByID[device.id] = retrieved
            targetPeripheral = retrieved
        } else {
            targetPeripheral = nil
        }

        updateConnectionState(isReconnect ? .reconnecting(device) : .connecting(device))

        if let peripheral = targetPeripheral {
            activePeripheral = peripheral
            peripheral.delegate = delegateProxy
            central.connect(peripheral, options: nil)
        } else {
            // Peripheral not cached yet; scan until it advertises and connect on discovery.
            pendingAction = .connect(device)
            beginScan(using: central)
        }
    }

    private func scheduleReconnect(for target: DJIMicDevice) {
        cancelReconnect()
        guard isEnabled, autoReconnect, savedTarget?.id == target.id else {
            return
        }

        updateConnectionState(.reconnecting(target))
        let delaySeconds = min(1 << min(reconnectAttempt, 5), 30)
        reconnectAttempt += 1

        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            guard self.isEnabled, self.autoReconnect, let currentTarget = self.savedTarget, currentTarget.id == target.id else {
                return
            }
            guard let central = self.centralManager, central.state == .poweredOn else {
                return
            }
            // Alternate between direct retrievePeripherals and scan fallback when repeated attempts fail.
            if self.reconnectAttempt.isMultiple(of: 2) {
                self.pendingAction = .connect(currentTarget)
                self.beginScan(using: central)
            } else {
                self.beginConnect(to: currentTarget, using: central, isReconnect: true)
            }
        }
    }

    private func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    private func syncState(for bluetoothState: CBManagerState) {
        switch bluetoothState {
        case .unsupported:
            updateConnectionState(.bluetoothUnavailable)
        case .unauthorized:
            updateConnectionState(.unauthorized)
        case .poweredOff:
            cancelReconnect()
            activePeripheral?.delegate = nil
            activePeripheral = nil
            connectedDevice = nil
            detector.reset()
            updateConnectionState(.poweredOff)
        case .poweredOn:
            if let action = pendingAction {
                switch action {
                case .scan:
                    beginScan(using: ensureCentralManager())
                case .connect(let device):
                    beginConnect(to: device, using: ensureCentralManager(), isReconnect: false)
                }
            } else if isEnabled, autoReconnect, let target = savedTarget {
                beginConnect(to: target, using: ensureCentralManager(), isReconnect: true)
            } else {
                updateConnectionState(.idle)
            }
        case .resetting, .unknown:
            break
        @unknown default:
            updateConnectionState(.bluetoothUnavailable)
        }
    }

    private func updateConnectionState(_ newState: DJIMicConnectionState) {
        guard connectionState != newState else { return }
        connectionState = newState
        emit(.connectionChanged(newState))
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
        let resolvedName = [fallbackName, peripheral.name, savedTarget?.id == peripheral.identifier ? savedTarget?.name : nil]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? "DJI Mic"
        return DJIMicDevice(id: peripheral.identifier, name: resolvedName, rssi: rssi)
    }

    // MARK: - Delegate handlers (main actor)

    private func handleDidUpdateState(_ central: CBCentralManager) {
        guard central === centralManager else { return }
        syncState(for: central.state)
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

        let isSavedTarget = savedTarget?.id == peripheral.identifier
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

        if case .connect(let target) = pendingAction, target.id == device.id {
            pendingAction = nil
            savedTarget = device
            let isReconnecting: Bool
            if case .reconnecting = connectionState {
                isReconnecting = true
            } else {
                isReconnecting = false
            }
            beginConnect(to: device, using: central, isReconnect: isReconnecting)
        }
    }

    private func handleDidConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager, peripheral.identifier == activePeripheral?.identifier else { return }
        pendingAction = nil
        reconnectAttempt = 0
        cancelReconnect()
        detector.reset()

        let device = deviceDescriptor(for: peripheral)
        savedTarget = device
        peripheral.delegate = delegateProxy
        peripheral.discoverServices([DJIMicUUIDs.serviceCBUUID])
    }

    private func handleDidFailToConnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager, peripheral.identifier == activePeripheral?.identifier else { return }
        detector.reset()
        activePeripheral = nil
        connectedDevice = nil

        if isEnabled, autoReconnect, let target = savedTarget, target.id == peripheral.identifier {
            scheduleReconnect(for: target)
        } else {
            updateConnectionState(.idle)
        }
    }

    private func handleDidDisconnect(_ central: CBCentralManager, peripheral: CBPeripheral) {
        guard central === centralManager else { return }
        let wasActive = peripheral.identifier == activePeripheral?.identifier
            || peripheral.identifier == connectedDevice?.id
        guard wasActive else { return }

        detector.reset()
        peripheral.delegate = nil
        activePeripheral = nil
        connectedDevice = nil

        if isEnabled, autoReconnect, let target = savedTarget, target.id == peripheral.identifier {
            scheduleReconnect(for: target)
        } else {
            updateConnectionState(.idle)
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
        savedTarget = device
        connectedDevice = device
        updateConnectionState(.connected(device))
    }

    private func handleDidUpdateValue(_ peripheral: CBPeripheral, characteristic: CBCharacteristic, error: Error?) {
        guard peripheral.identifier == activePeripheral?.identifier,
              characteristic.uuid == DJIMicUUIDs.notifyCharacteristicCBUUID,
              error == nil,
              let data = characteristic.value else {
            return
        }

        do {
            let frame = try DUMLFrame(data: data)
            if let telemetry = try? DJIMicTelemetry(frame: frame) {
                latestTelemetry = telemetry
                emit(.telemetry(telemetry))

                let transition = detector.process(telemetry)
                if case .toggled(let isRecording) = transition {
                    emit(.buttonToggled(isRecording: isRecording, telemetry: telemetry))
                    onButtonToggle?(isRecording)
                }
            } else if let deviceInfo = DJIMicDeviceInfo(frame: frame) {
                latestDeviceInfo = deviceInfo
            }
        } catch let parseError as DJIMicParseError {
            if case .truncatedFrame(let expected, let actual) = parseError {
                emit(.truncatedMTU(expected: expected, actual: actual))
            }
        } catch {
            // Non-protocol errors are ignored without disturbing detector baseline.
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
