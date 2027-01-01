import Foundation

/// A machine being added to an AI app connection, written before its grant is made. If the
/// app dies before the gateway has the grant, this is all that still points to it.
public struct McpPendingAdd: Codable, Equatable, Sendable {
    public let account: String
    public let cid: String
    public let devicePub: String
    /// The saved machine, or the one behind it (`McpMachineID`).
    public let machineID: String

    enum CodingKeys: String, CodingKey {
        case account
        case cid
        case devicePub = "device_pub"
        case machineID = "machine"
    }
}

/// Keeps the pending adds on this device, over restarts and sign-outs.
public protocol McpPendingAddStore: Sendable {
    func loadPendingAdds() throws -> [McpPendingAdd]
    func savePendingAdds(_ records: [McpPendingAdd]) throws
}

public final class InMemoryMcpPendingAddStore: McpPendingAddStore, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [McpPendingAdd]

    public init(_ records: [McpPendingAdd] = []) { self.records = records }

    public func loadPendingAdds() -> [McpPendingAdd] { lock.withLock { records } }
    public func savePendingAdds(_ records: [McpPendingAdd]) { lock.withLock { self.records = records } }
}
