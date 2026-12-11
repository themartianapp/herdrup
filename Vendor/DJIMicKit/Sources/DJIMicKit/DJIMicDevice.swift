@_exported import DJIMicProtocol
import Foundation

/// A discovered or saved DJI Mic BLE transmitter.
public struct DJIMicDevice: Identifiable, Equatable, Hashable, Sendable {
    /// CoreBluetooth peripheral identifier (`CBPeripheral.identifier`).
    public let id: UUID

    /// Human-readable advertised device name (e.g. `"DJI Mic 3 TX-f8a77d"`).
    public let name: String

    /// Last observed RSSI in dBm, if available (`nil` when unavailable or restored from saved UUID).
    public let rssi: Int?

    public init(id: UUID, name: String, rssi: Int? = nil) {
        self.id = id
        self.name = name
        self.rssi = rssi
    }
}
