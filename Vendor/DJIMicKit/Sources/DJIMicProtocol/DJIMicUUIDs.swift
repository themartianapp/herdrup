import Foundation

/// Bluetooth LE GATT identifiers and advertising helpers for DJI Mic transmitters.
public enum DJIMicUUIDs: Sendable {
    /// Primary DJI Mic telemetry BLE service UUID (`0xFFF0`).
    public static let serviceUUIDString = "0000FFF0-0000-1000-8000-00805F9B34FB"

    /// Short 16-bit form of ``serviceUUIDString``.
    public static let serviceShortUUIDString = "FFF0"

    /// Telemetry notification characteristic UUID (`0xFFF4`).
    public static let notifyCharacteristicUUIDString = "0000FFF4-0000-1000-8000-00805F9B34FB"

    /// Short 16-bit form of ``notifyCharacteristicUUIDString``.
    public static let notifyCharacteristicShortUUIDString = "FFF4"

    /// Auxiliary characteristic UUID (`0xFFF3`) exposed by DJI Mic GATT service.
    public static let auxiliaryCharacteristicFFF3UUIDString = "0000FFF3-0000-1000-8000-00805F9B34FB"

    /// Auxiliary characteristic UUID (`0xFFF5`) exposed by DJI Mic GATT service.
    public static let auxiliaryCharacteristicFFF5UUIDString = "0000FFF5-0000-1000-8000-00805F9B34FB"

    /// Bluetooth SIG Company Identifier for SZ DJI TECHNOLOGY CO., LTD. (`0x08AA`).
    public static let djiManufacturerID: UInt16 = 0x08AA

    /// Minimum ATT MTU needed to receive a complete 48-byte DUML telemetry notification
    /// (48 bytes payload + 3 bytes ATT notification header = 51 bytes; >52 bytes recommended).
    public static let minimumRequiredMTU = 53

    /// Known advertised local-name prefixes for DJI Mic transmitters.
    public static let deviceNamePrefixes: [String] = [
        "DJI Mic",
        "DJI-Mic",
    ]

    /// Extracts the little-endian 16-bit Bluetooth SIG company identifier from BLE
    /// Manufacturer Specific Data, if at least 2 bytes are present.
    public static func manufacturerCompanyID(from manufacturerData: Data?) -> UInt16? {
        guard let data = manufacturerData, data.count >= 2 else {
            return nil
        }
        let start = data.startIndex
        let low = UInt16(data[start])
        let high = UInt16(data[data.index(after: start)])
        return low | (high << 8)
    }

    /// Returns `true` if `manufacturerData` begins with DJI's Bluetooth SIG company ID (`0x08AA`).
    public static func hasDJIManufacturerID(_ manufacturerData: Data?) -> Bool {
        manufacturerCompanyID(from: manufacturerData) == djiManufacturerID
    }

    /// Returns `true` if any UUID string represents the DJI Mic `0xFFF0` service.
    public static func hasServiceFFF0(_ serviceUUIDs: [String]) -> Bool {
        serviceUUIDs.contains { raw in
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return normalized == serviceShortUUIDString
                || normalized == "0XFFF0"
                || normalized == serviceUUIDString
        }
    }

    /// Returns `true` if `name` starts with a known DJI Mic advertised prefix (case-insensitive).
    public static func hasDJIMicName(_ name: String?) -> Bool {
        guard let name else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return deviceNamePrefixes.contains { prefix in
            trimmed.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
        }
    }

    /// Returns `true` if a BLE advertisement matches a DJI Mic transmitter.
    ///
    /// Matches when either:
    /// - The advertised device name starts with `"DJI Mic"` (e.g. `"DJI Mic 3 TX-f8a77d"`), or
    /// - The advertisement carries both the `0xFFF0` service UUID and DJI's manufacturer ID (`0x08AA`).
    public static func isDJIMicAdvertising(
        name: String?,
        serviceUUIDs: [String],
        manufacturerData: Data?
    ) -> Bool {
        if hasDJIMicName(name) {
            return true
        }
        return hasServiceFFF0(serviceUUIDs) && hasDJIManufacturerID(manufacturerData)
    }
}
