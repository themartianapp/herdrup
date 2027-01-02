import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - herdr `mcp.grant.*` wire types (capability `mcp_grants`)

/// One agent allowed by an MCP grant (`mcp.grant.create` / `mcp.grant.update`).
public struct McpAgentTarget: Codable, Equatable, Hashable, Sendable {
    public let terminalID: String
    public let agentSession: String?

    public init(terminalID: String, agentSession: String? = nil) {
        self.terminalID = terminalID
        self.agentSession = agentSession
    }

    enum CodingKeys: String, CodingKey {
        case terminalID = "terminal_id"
        case agentSession = "agent_session"
    }
}

/// Parameters for `mcp.grant.create`.
public struct McpGrantCreateParams: Encodable, Equatable, Sendable {
    public let label: String
    public let devicePub: String
    public let agents: [McpAgentTarget]
    public let machineLabel: String
    /// The machine behind the connected one that gets the grant; nil is the connected one.
    public let machine: String?

    public init(
        label: String,
        devicePub: String,
        agents: [McpAgentTarget],
        machineLabel: String,
        machine: String? = nil
    ) {
        self.label = label
        self.devicePub = devicePub
        self.agents = agents
        self.machineLabel = machineLabel
        self.machine = machine
    }

    enum CodingKeys: String, CodingKey {
        case label
        case devicePub = "device_pub"
        case agents
        case machineLabel = "machine_label"
        case machine
    }
}

/// Parameters for `mcp.grant.update`.
public struct McpGrantUpdateParams: Encodable, Equatable, Sendable {
    public let grantID: String
    public let agents: [McpAgentTarget]
    public let machine: String?

    public init(
        grantID: String,
        agents: [McpAgentTarget],
        machine: String? = nil
    ) {
        self.grantID = grantID
        self.agents = agents
        self.machine = machine
    }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id"
        case agents
        case machine
    }
}

/// Parameters for `mcp.grant.list`.
public struct McpGrantListParams: Encodable, Equatable, Sendable {
    public let machine: String?

    public init(machine: String? = nil) {
        self.machine = machine
    }
}

/// Parameters for `mcp.grant.revoke`.
public struct McpGrantRevokeParams: Encodable, Equatable, Sendable {
    public let grantID: String
    public let machine: String?

    public init(grantID: String, machine: String? = nil) {
        self.grantID = grantID
        self.machine = machine
    }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id"
        case machine
    }
}

/// One MCP grant returned by `mcp.grant.list` and `mcp.grant.update`.
public struct McpGrantInfo: Codable, Equatable, Sendable {
    public let grantID: String
    public let label: String
    public let devicePub: String
    public let fingerprint: String
    public let machineLabel: String
    public let agents: [McpAgentTarget]
    public let createdMs: UInt64
    public let updatedMs: UInt64?
    public let expiresMs: UInt64?
    public let lastSeenMs: UInt64?
    public let revoked: Bool

    public init(
        grantID: String,
        label: String,
        devicePub: String,
        fingerprint: String,
        machineLabel: String,
        agents: [McpAgentTarget],
        createdMs: UInt64,
        updatedMs: UInt64? = nil,
        expiresMs: UInt64? = nil,
        lastSeenMs: UInt64? = nil,
        revoked: Bool
    ) {
        self.grantID = grantID
        self.label = label
        self.devicePub = devicePub
        self.fingerprint = fingerprint
        self.machineLabel = machineLabel
        self.agents = agents
        self.createdMs = createdMs
        self.updatedMs = updatedMs
        self.expiresMs = expiresMs
        self.lastSeenMs = lastSeenMs
        self.revoked = revoked
    }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id"
        case label
        case devicePub = "device_pub"
        case fingerprint
        case machineLabel = "machine_label"
        case agents
        case createdMs = "created_ms"
        case updatedMs = "updated_ms"
        case expiresMs = "expires_ms"
        case lastSeenMs = "last_seen_ms"
        case revoked
    }
}

/// Result of `mcp.grant.create`.
public struct McpGrantCreated: Decodable, Equatable, Sendable {
    public let grantID: String
    public let fingerprint: String
    public let hostID: String
    public let nodePub: String
    public let relayURL: String
    public let agents: [McpAgentTarget]

    public init(
        grantID: String,
        fingerprint: String,
        hostID: String,
        nodePub: String,
        relayURL: String,
        agents: [McpAgentTarget]
    ) {
        self.grantID = grantID
        self.fingerprint = fingerprint
        self.hostID = hostID
        self.nodePub = nodePub
        self.relayURL = relayURL
        self.agents = agents
    }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id"
        case fingerprint
        case hostID = "host_id"
        case nodePub = "node_pub"
        case relayURL = "relay_url"
        case agents
    }
}

/// Result of `mcp.grant.update`.
public struct McpGrantUpdated: Decodable, Equatable, Sendable {
    public let grant: McpGrantInfo

    public init(grant: McpGrantInfo) {
        self.grant = grant
    }
}

/// Result of `mcp.grant.list`.
public struct McpGrantList: Decodable, Equatable, Sendable {
    public let grants: [McpGrantInfo]
    public let relayURL: String

    public init(grants: [McpGrantInfo], relayURL: String) {
        self.grants = grants
        self.relayURL = relayURL
    }

    enum CodingKeys: String, CodingKey {
        case grants
        case relayURL = "relay_url"
    }
}

/// Result of `mcp.grant.revoke`.
public struct McpGrantRevoked: Decodable, Equatable, Sendable {
    public let grantID: String
    public let revoked: Bool
    public let closedStreams: Int

    public init(grantID: String, revoked: Bool, closedStreams: Int) {
        self.grantID = grantID
        self.revoked = revoked
        self.closedStreams = closedStreams
    }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id"
        case revoked
        case closedStreams = "closed_streams"
    }
}

// MARK: - MCP Connect data model (matches desktop `mcpConnectModel.ts` & `desk_mcp_connect.go`)

/// A parsed `herdrup://mcp-connect?gateway=...&request=...` deep link.
public struct McpConnectLink: Equatable, Hashable, Sendable {
    public let gateway: String
    public let requestID: String

    public init(gateway: String, requestID: String) {
        self.gateway = gateway
        self.requestID = requestID
    }
}

/// A pending OAuth request returned by `GET /v1/mcp/requests/:id`.
public struct McpConnectRequest: Equatable, Sendable {
    public let gateway: String
    public let requestID: String
    public let clientName: String
    public let redirectHost: String
    public let devicePub: String
    public let expiresMs: Int64

    public init(
        gateway: String,
        requestID: String,
        clientName: String,
        redirectHost: String,
        devicePub: String,
        expiresMs: Int64
    ) {
        self.gateway = gateway
        self.requestID = requestID
        self.clientName = clientName
        self.redirectHost = redirectHost
        self.devicePub = devicePub
        self.expiresMs = expiresMs
    }
}

/// One active local agent selectable for an MCP connection.
public struct McpConnectAgent: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { terminalID }
    public let terminalID: String
    public let name: String
    public let title: String
    public let agent: String

    public init(
        terminalID: String,
        name: String,
        title: String = "",
        agent: String = ""
    ) {
        self.terminalID = terminalID
        self.name = name
        self.title = title
        self.agent = agent
    }

    /// Subtitle matching desktop: `agent · title` (omitting title when equal to name).
    public var subtitle: String {
        let parts = [agent, (!title.isEmpty && title != name) ? title : ""]
            .filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    /// Case-insensitive substring match against agent name, title, harness, or terminal ID.
    public func matches(query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return true }
        return name.lowercased().contains(trimmed)
            || title.lowercased().contains(trimmed)
            || agent.lowercased().contains(trimmed)
            || terminalID.lowercased().contains(trimmed)
    }
}

/// Active agents grouped under one saved owner machine advertising `capabilities.mcp_grants`.
public struct McpConnectMachineAgents: Identifiable, Equatable, Sendable {
    public var id: String { machineID }
    public let machineID: String
    public let machineLabel: String
    public fileprivate(set) var agents: [McpConnectAgent]
    /// Agents of this machine left out of `agents` because they sleep (archived).
    public let asleep: Int
    /// Why this machine cannot share its agents now; nil when it can.
    public let unavailable: McpMachineUnavailable?
    /// What the machine answered when asked for its grants; only machines behind a hub are asked.
    fileprivate var grants: [McpGrantInfo]?

    public init(
        machineID: String,
        machineLabel: String,
        agents: [McpConnectAgent],
        asleep: Int = 0,
        unavailable: McpMachineUnavailable? = nil
    ) {
        self.machineID = machineID
        self.machineLabel = machineLabel
        self.agents = agents
        self.asleep = asleep
        self.unavailable = unavailable
    }

    public var asleepNote: String? { McpConnectModel.asleepNote(asleep) }

    public var unavailableNote: String? {
        switch unavailable {
        case .needsUpdate: return "\(machineLabel): update herdr on it to share its agents"
        case .unreachable: return "\(machineLabel) is not reachable"
        case nil: return nil
        }
    }
}

public enum McpMachineUnavailable: Equatable, Sendable {
    case needsUpdate, unreachable
}

/// The ID of a machine seen only through a saved one: `<saved ID>/<ID on that machine>`.
/// Neither part can contain a `/`.
public enum McpMachineID {
    public static func encode(hub: String, inner: String) -> String { "\(hub)/\(inner)" }

    /// nil for the ID of a saved machine.
    public static func parse(_ id: String) -> (hub: String, inner: String)? {
        guard let slash = id.firstIndex(of: "/") else { return nil }
        let hub = String(id[..<slash]), inner = String(id[id.index(after: slash)...])
        return hub.isEmpty || inner.isEmpty ? nil : (hub, inner)
    }
}

/// The set of terminal IDs chosen on one saved machine.
public struct McpConnectSelection: Equatable, Sendable {
    public let machineID: String
    public let agents: [String]

    public init(machineID: String, agents: [String]) {
        self.machineID = machineID
        self.agents = agents
    }
}

/// Structured outcome of approving a pending MCP OAuth request.
public struct McpConnectApproveResult: Equatable, Sendable {
    public let approved: Bool
    public let wrongCode: Bool
    public let attemptsLeft: Int
    public let denied: Bool
    public let notPending: Bool
    public let problem: String?

    public init(
        approved: Bool,
        wrongCode: Bool = false,
        attemptsLeft: Int = 0,
        denied: Bool = false,
        notPending: Bool = false,
        problem: String? = nil
    ) {
        self.approved = approved
        self.wrongCode = wrongCode
        self.attemptsLeft = attemptsLeft
        self.denied = denied
        self.notPending = notPending
        self.problem = problem
    }
}

/// One machine entry on a gateway MCP connection.
public struct McpConnectionMachine: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(hostID):\(grantID)" }
    public let hostID: String
    public let machineLabel: String
    public let grantID: String
    public let agentCount: Int

    public init(hostID: String, machineLabel: String, grantID: String, agentCount: Int) {
        self.hostID = hostID
        self.machineLabel = machineLabel
        self.grantID = grantID
        self.agentCount = agentCount
    }

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id"
        case machineLabel = "machine_label"
        case grantID = "grant_id"
        case agentCount = "agent_count"
    }
}

/// One AI app connection from `GET /v1/mcp/connections`.
public struct McpConnection: Codable, Equatable, Sendable, Identifiable {
    public var id: String { cid }
    public let cid: String
    public let label: String
    public let clientName: String
    public let machines: [McpConnectionMachine]
    public let createdMs: Int64
    public let lastUsedMs: Int64
    public let endedMs: Int64?
    public let endReason: String?
    /// nil on a gateway from before machines could be added or removed.
    private let machinesEditable: Bool?
    /// The app's key that a grant for it names; nil until the app first called the gateway.
    public let devicePub: String?

    public init(
        cid: String,
        label: String,
        clientName: String,
        machines: [McpConnectionMachine],
        createdMs: Int64,
        lastUsedMs: Int64,
        endedMs: Int64? = nil,
        endReason: String? = nil,
        canEditMachines: Bool = false,
        devicePub: String? = nil
    ) {
        self.cid = cid
        self.label = label
        self.clientName = clientName
        self.machines = machines
        self.createdMs = createdMs
        self.lastUsedMs = lastUsedMs
        self.endedMs = endedMs
        self.endReason = endReason
        self.machinesEditable = canEditMachines
        self.devicePub = devicePub
    }

    public var isEnded: Bool { endedMs != nil }
    /// Whether the gateway adds machines to this connection and removes them from it.
    public var canEditMachines: Bool { machinesEditable == true }

    enum CodingKeys: String, CodingKey {
        case cid
        case label
        case clientName = "client_name"
        case machines
        case createdMs = "created_ms"
        case lastUsedMs = "last_used_ms"
        case machinesEditable = "can_edit_machines"
        case devicePub = "device_pub"
        case endedMs = "ended_ms"
        case endReason = "end_reason"
    }
}

// MARK: - Pure model logic (matches desktop `mcpConnectModel.ts` & `desk_mcp_connect.go`)

public enum McpConnectModel {
    public static let remoteURL = "https://mcp.herdrup.app/mcp"
    public static let gatewayOrigin = "https://mcp.herdrup.app"
    public static let maxMachines = 16
    public static let maxLabelCount = 64
    public static let maxResponseBytes = 1 << 20

    private static let humanCodeAlphabet: Set<Character> = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    private static let idCharacters: Set<Character> = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"
    )

    public enum LinkParseResult: Equatable, Sendable {
        case notMcpLink
        case valid(McpConnectLink)
        case invalid(String)
    }

    public static let unrecognizedGatewayMessage = "This MCP connection link points to an unrecognized gateway."
    public static let invalidRequestMessage = "This MCP connection link is missing a valid request ID."

    public static func isValidID(_ raw: String) -> Bool {
        let count = raw.count
        guard count >= 1 && count <= 128 else { return false }
        return raw.allSatisfy { idCharacters.contains($0) }
    }

    /// Accepts only the canonical allowlisted gateway origin (`https://mcp.herdrup.app`).
    public static func validateGateway(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.scheme == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil,
              let host = components.host,
              host.lowercased() == "mcp.herdrup.app",
              components.path.isEmpty || components.path == "/"
        else { return nil }
        return gatewayOrigin
    }

    /// Parses `herdrup://mcp-connect?gateway=...&request=...` (including `herdrup://mcp-connect/?...`).
    public static func parseLink(_ text: String) -> LinkParseResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme, scheme.lowercased() == "herdrup",
              let host = components.host, host.lowercased() == "mcp-connect"
        else {
            return .notMcpLink
        }
        guard components.path.isEmpty || components.path == "/" else {
            return .invalid(invalidRequestMessage)
        }
        let items = components.queryItems ?? []
        let rawGateway = items.first(where: { $0.name == "gateway" })?.value ?? ""
        guard let gateway = validateGateway(rawGateway) else {
            return .invalid(unrecognizedGatewayMessage)
        }
        let requestID = (items.first(where: { $0.name == "request" })?.value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidID(requestID) else {
            return .invalid(invalidRequestMessage)
        }
        return .valid(McpConnectLink(gateway: gateway, requestID: requestID))
    }

    /// Uppercases and strips whitespace and dashes.
    public static func normalizeHumanCode(_ raw: String) -> String {
        String(
            raw.uppercased().filter { ch in
                ch != "-" && !ch.isWhitespace
            }
        )
    }

    /// True when `raw` normalizes to 8 characters in the unambiguous alphabet (no 0, 1, I, O).
    public static func isCompleteHumanCode(_ raw: String) -> Bool {
        let normalized = normalizeHumanCode(raw)
        return normalized.count == 8 && normalized.allSatisfy { humanCodeAlphabet.contains($0) }
    }

    public static func agentSelectionKey(machineID: String, terminalID: String) -> String {
        "\(machineID)\u{0}\(terminalID)"
    }

    public static func canApprove(
        code: String,
        label: String,
        selectedCount: Int,
        busy: Bool,
        ended: Bool
    ) -> Bool {
        !busy
            && !ended
            && isCompleteHumanCode(code)
            && !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && label.trimmingCharacters(in: .whitespacesAndNewlines).count <= maxLabelCount
            && selectedCount > 0
    }

    public static func wrongCodeMessage(attemptsLeft: Int) -> String {
        if attemptsLeft <= 0 {
            return "Too many wrong codes. This connection request was denied."
        }
        if attemptsLeft == 1 {
            return "Wrong code. 1 attempt left."
        }
        return "Wrong code. \(attemptsLeft) attempts left."
    }

    public static func selectionPayload(
        machines: [McpConnectMachineAgents],
        selected: Set<String>
    ) -> [McpConnectSelection] {
        var out: [McpConnectSelection] = []
        for machine in machines {
            var agents: [String] = []
            for agent in machine.agents {
                if selected.contains(agentSelectionKey(machineID: machine.machineID, terminalID: agent.terminalID)) {
                    agents.append(agent.terminalID)
                }
            }
            if !agents.isEmpty {
                out.append(McpConnectSelection(machineID: machine.machineID, agents: agents))
            }
        }
        return out
    }

    /// Builds the `mcp.grant.update` target list for one machine: keeps existing
    /// targets verbatim (preserving `agentSession` pins and order) for every
    /// terminal ID that stays selected, and appends bare targets for newly
    /// selected terminal IDs.
    public static func mergedGrantTargets(
        existing: [McpAgentTarget],
        selectedTerminalIDs: [String]
    ) -> [McpAgentTarget] {
        let selected = Set(selectedTerminalIDs)
        var out: [McpAgentTarget] = []
        var covered: Set<String> = []
        for target in existing {
            if selected.contains(target.terminalID) {
                out.append(target)
                covered.insert(target.terminalID)
            }
        }
        for tid in selectedTerminalIDs {
            if covered.insert(tid).inserted {
                out.append(McpAgentTarget(terminalID: tid))
            }
        }
        return out
    }

    /// Builds the `mcp.grant.update` target list for one machine from the edit sheet's
    /// displayed agent list and full selected set, ensuring selected inactive/hidden agents
    /// and their `agentSession` pins are never silently dropped.
    public static func selectedGrantTargets(
        existing: [McpAgentTarget],
        agents: [McpConnectAgent],
        selected: Set<String>
    ) -> [McpAgentTarget] {
        let ordered = agents.map(\.terminalID).filter { selected.contains($0) }
        let extra = selected.subtracting(ordered).sorted()
        return mergedGrantTargets(existing: existing, selectedTerminalIDs: ordered + extra)
    }

    /// Maps `agent.list` entries to the selectable active agents of one machine: the one that
    /// answered, or `machine` behind it. Drops the agents of other machines, archived agents,
    /// and entries without a terminal ID.
    public static func localActiveAgents(from listed: [AgentInfo], machine: String? = nil) -> [McpConnectAgent] {
        listed.compactMap { info in
            guard (info.machineID ?? "") == (machine ?? "") else { return nil }
            guard info.archived == nil, let tid = ownTerminalID(info), !tid.isEmpty else { return nil }
            return makeAgent(from: info, terminalID: tid, titleOverride: nil)
        }
    }

    /// How many agents of that same machine sleep (archived), apart from those in `shown`.
    public static func asleepCount(
        in listed: [AgentInfo], machine: String? = nil, notIn shown: [McpConnectAgent] = []
    ) -> Int {
        let shownIDs = Set(shown.map(\.terminalID))
        return listed.count { info in
            guard info.archived != nil, (info.machineID ?? "") == (machine ?? ""),
                  let tid = ownTerminalID(info), !tid.isEmpty else { return false }
            return !shownIDs.contains(tid)
        }
    }

    /// The line under a machine or folder whose sleeping agents are not offered.
    public static func asleepNote(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return "\(count) asleep. Wake \(count == 1 ? "it" : "them") to share."
    }

    /// The listing machine puts `<machine_id>/` before the names and IDs of agents behind it;
    /// a grant takes the ID their own machine uses.
    private static func ownTerminalID(_ info: AgentInfo) -> String? {
        info.terminalID.map { withoutMachine($0, info) }
    }

    private static func withoutMachine(_ raw: String, _ info: AgentInfo) -> String {
        guard let machine = info.machineID, !machine.isEmpty, raw.hasPrefix("\(machine)/") else { return raw }
        return String(raw.dropFirst(machine.count + 1))
    }

    /// Builds the agent rows for Settings › Edit agents: every local active agent plus any
    /// currently granted agent that is archived or missing from `agent.list`, so the owner
    /// can see and untick inactive granted agents and counts always match visible rows.
    public static func editAgents(
        from listed: [AgentInfo],
        machine: String? = nil,
        grantedTargets: [McpAgentTarget]
    ) -> [McpConnectAgent] {
        var result = localActiveAgents(from: listed, machine: machine)
        var seen = Set(result.map(\.terminalID))
        var localByTID: [String: AgentInfo] = [:]
        for info in listed {
            guard (info.machineID ?? "") == (machine ?? "") else { continue }
            guard let tid = ownTerminalID(info), !tid.isEmpty, localByTID[tid] == nil else { continue }
            localByTID[tid] = info
        }
        for target in grantedTargets {
            let tid = target.terminalID
            guard !tid.isEmpty, seen.insert(tid).inserted else { continue }
            if let info = localByTID[tid] {
                result.append(makeAgent(from: info, terminalID: tid, titleOverride: "Archived"))
            } else {
                result.append(McpConnectAgent(terminalID: tid, name: tid, title: "Not currently active"))
            }
        }
        return result
    }

    private static func makeAgent(
        from info: AgentInfo,
        terminalID tid: String,
        titleOverride: String?
    ) -> McpConnectAgent {
        let rawName = info.name.map { withoutMachine($0, info) }?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = info.terminalTitleStripped?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (rawName?.isEmpty == false ? rawName : nil)
            ?? (rawTitle?.isEmpty == false ? rawTitle : nil)
            ?? tid
        let harness = info.agent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return McpConnectAgent(
            terminalID: tid,
            name: displayName,
            title: titleOverride ?? (rawTitle ?? ""),
            agent: harness
        )
    }

    /// Readable error text for machine, timeout, and gateway failures.
    public static func describeError(_ error: Error) -> String {
        switch error {
        case WebAccessApproval.Failure.timedOut:
            return "timed out"
        case let localized as LocalizedError where localized.errorDescription != nil:
            return localized.errorDescription ?? WebAccessApproval.describe(error)
        default:
            return WebAccessApproval.describe(error)
        }
    }

    /// Saves changed (or previously uncertain) machine grants in order, refreshing each
    /// machine's baseline from the returned `McpGrantInfo` after each successful update and
    /// marking a failed/unanswered machine's baseline uncertain so it is never skipped on
    /// the next Save.
    public static func saveGrantEdits(
        states: [McpMachineGrantEditState],
        selections: [String: Set<String>],
        update: @Sendable (_ grantID: String, _ machineID: String, _ targets: [McpAgentTarget]) async throws -> McpGrantInfo
    ) async -> (states: [McpMachineGrantEditState], error: Error?) {
        var updated = states
        for index in updated.indices {
            let state = updated[index]
            guard state.error == nil, let machineID = state.machineID else { continue }
            let selected = selections[state.id] ?? []
            guard state.needsSave(selected: selected) else { continue }
            let targets = selectedGrantTargets(
                existing: state.grantedTargets,
                agents: state.agents,
                selected: selected
            )
            do {
                let grant = try await update(state.grantID, machineID, targets)
                updated[index] = state.applyingUpdatedGrant(grant)
            } catch {
                updated[index] = state.markingBaselineUncertain()
                return (updated, error)
            }
        }
        return (updated, nil)
    }

    /// Filters machines and their agents by case-insensitive substring match against
    /// agent name, title, harness, terminal ID, or machine label.
    public static func filterMachines(
        _ machines: [McpConnectMachineAgents],
        query: String
    ) -> [McpConnectMachineAgents] {
        filter(machines, query: query, label: \.machineLabel, agents: \.agents)
    }

    /// The same search over the machines of Settings › Edit agents.
    public static func filterMachines(
        _ states: [McpMachineGrantEditState],
        query: String
    ) -> [McpMachineGrantEditState] {
        filter(states, query: query, label: \.machineLabel, agents: \.agents)
    }

    /// A machine whose label matches keeps all its agents; another keeps the matching ones,
    /// and is left out without any.
    private static func filter<Machine>(
        _ machines: [Machine],
        query: String,
        label: KeyPath<Machine, String>,
        agents: WritableKeyPath<Machine, [McpConnectAgent]>
    ) -> [Machine] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return machines }
        return machines.compactMap { machine in
            if machine[keyPath: label].lowercased().contains(trimmed) { return machine }
            let matching = machine[keyPath: agents].filter { $0.matches(query: trimmed) }
            guard !matching.isEmpty else { return nil }
            var filtered = machine
            filtered[keyPath: agents] = matching
            return filtered
        }
    }

    /// Whether the edit sheet may save: an agent must stay shared. A connection whose
    /// machines cannot be changed must keep one on every machine.
    public static func canSaveEdits(
        _ states: [McpMachineGrantEditState],
        selections: [String: Set<String>],
        canEditMachines: Bool
    ) -> Bool {
        let editable = states.filter(\.isEditable)
        let ticked = editable.count { selections[$0.id]?.isEmpty == false }
        guard canEditMachines else { return ticked > 0 && ticked == editable.count }
        // A machine out of reach keeps its agents.
        return ticked > 0 || (!editable.isEmpty && states.contains { $0.machineID == nil })
    }

    public static func formatConnectionMachines(_ machines: [McpConnectionMachine]) -> String {
        if machines.isEmpty { return "No machines" }
        let totalAgents = machines.reduce(0) { $0 + max(0, $1.agentCount) }
        let agentPart = "\(totalAgents) \(totalAgents == 1 ? "agent" : "agents")"
        if machines.count == 1 {
            return "\(machines[0].machineLabel) · \(agentPart)"
        }
        return "\(machines.count) machines · \(agentPart)"
    }

    public static func formatRelativeTime(timestampMs: Int64, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        guard timestampMs > 0 else { return "Never" }
        let diff = max(Int64(0), nowMs - timestampMs)
        let sec = diff / 1000
        if sec < 60 { return "Just now" }
        let min = sec / 60
        if min < 60 { return "\(min)m ago" }
        let hrs = min / 60
        if hrs < 24 { return "\(hrs)h ago" }
        let days = hrs / 24
        if days < 30 { return "\(days)d ago" }
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return formatter.string(from: date)
    }

    public static func formatEndReason(_ reason: String?) -> String {
        switch reason {
        case "revoked_by_client": return "Revoked by app"
        case "refresh_reused": return "Ended (token reused)"
        case "idle": return "Expired (inactive)"
        case "redemption_failed": return "Failed to connect"
        case "expired_unredeemed": return "Expired before connecting"
        case "too_many_connections": return "Connection limit reached"
        default: return "Ended"
        }
    }

    public static func sortConnections(_ connections: [McpConnection]) -> [McpConnection] {
        connections.sorted { a, b in
            if a.isEnded != b.isEnded { return !a.isEnded }
            let aTime = a.isEnded ? (a.endedMs ?? a.lastUsedMs) : a.lastUsedMs
            let bTime = b.isEnded ? (b.endedMs ?? b.lastUsedMs) : b.lastUsedMs
            return aTime > bTime
        }
    }
}

// MARK: - Gateway HTTP client

public enum McpGatewayError: Error, LocalizedError, Equatable, Sendable {
    case invalidGateway
    case invalidRequestID
    case invalidConnectionID
    case invalidLabel
    case signedOut
    case unauthorized
    case notFound
    case conflict
    case rateLimited
    case responseTooLarge
    case serverError(status: Int, code: String?)
    case unreachable(String)
    case malformed(String)
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .invalidGateway:
            return McpConnectModel.unrecognizedGatewayMessage
        case .invalidRequestID:
            return McpConnectModel.invalidRequestMessage
        case .invalidConnectionID:
            return "Invalid connection ID."
        case .invalidLabel:
            return "Enter a label (1 to 64 characters)."
        case .signedOut:
            return "Sign in to your HerdrUp account first."
        case .unauthorized:
            return "Your HerdrUp sign-in expired. Sign in again in Settings."
        case .notFound:
            return "This connection request was not found or has expired."
        case .conflict:
            return "This connection request is no longer pending."
        case .rateLimited:
            return "Too many requests to the MCP gateway. Try again in a moment."
        case .responseTooLarge:
            return "MCP gateway response was unexpectedly large."
        case .serverError(let status, let code):
            if let code, !code.isEmpty {
                return "MCP gateway error (\(status) \(code))"
            }
            return "MCP gateway returned HTTP \(status)"
        case .unreachable(let detail):
            return "Couldn't reach the MCP gateway: \(detail)"
        case .malformed(let detail):
            return detail
        case .message(let text):
            return text
        }
    }
}

/// Payload for one machine in `POST /v1/mcp/requests/:id/approve` and
/// `POST /v1/mcp/connections/:cid/machines`.
public struct McpApproveMachinePayload: Codable, Equatable, Sendable {
    public let hostID: String
    public let nodePub: String
    public let relayURL: String
    public let grantID: String
    public let machineLabel: String
    public let agentCount: Int
    /// The dead grant under which the connection already has this host.
    public let replacesGrantID: String?

    public init(
        hostID: String,
        nodePub: String,
        relayURL: String,
        grantID: String,
        machineLabel: String,
        agentCount: Int,
        replacesGrantID: String? = nil
    ) {
        self.hostID = hostID
        self.nodePub = nodePub
        self.relayURL = relayURL
        self.grantID = grantID
        self.machineLabel = machineLabel
        self.agentCount = agentCount
        self.replacesGrantID = replacesGrantID
    }

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id"
        case nodePub = "node_pub"
        case relayURL = "relay_url"
        case grantID = "grant_id"
        case machineLabel = "machine_label"
        case agentCount = "agent_count"
        case replacesGrantID = "replaces_grant_id"
    }
}

extension McpApproveMachinePayload {
    /// The machine as the gateway stores it, from the grant just made there for
    /// `targetCount` agents.
    init(grant: McpGrantCreated, machineLabel: String, targetCount: Int, replacesGrantID: String? = nil) {
        self.init(
            hostID: grant.hostID,
            nodePub: grant.nodePub,
            relayURL: grant.relayURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
            grantID: grant.grantID,
            machineLabel: machineLabel,
            agentCount: grant.agents.isEmpty ? targetCount : grant.agents.count,
            replacesGrantID: replacesGrantID
        )
    }
}

/// Authenticated HTTP client for `https://mcp.herdrup.app/v1/mcp/*`.
/// Uses `AccountSession.authorized` so 401 triggers single-flight token refresh and one retry,
/// matching desktop's `mcpGatewayDo`. Never logs bearer tokens, codes, or secrets.
public struct McpGatewayClient: Sendable {
    public static let timeout: TimeInterval = 20

    private let baseURLOverride: URL?
    private let urlSession: URLSession

    public init(baseURLOverride: URL? = nil, urlSession: URLSession? = nil) {
        self.baseURLOverride = baseURLOverride
        if let urlSession {
            self.urlSession = urlSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = Self.timeout
            config.urlCache = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            self.urlSession = URLSession(configuration: config)
        }
    }

    public func getRequest(
        gateway: String,
        requestID: String,
        session: AccountSession
    ) async throws -> McpConnectRequest {
        guard let gw = McpConnectModel.validateGateway(gateway) else {
            throw McpGatewayError.invalidGateway
        }
        let rid = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(rid) else {
            throw McpGatewayError.invalidRequestID
        }
        let (status, data) = try await perform(
            gateway: gw,
            method: "GET",
            path: "/v1/mcp/requests/\(rid)",
            body: Optional<EmptyBody>.none,
            session: session
        )
        guard status == 200 else {
            throw Self.mapGatewayError(status: status, data: data)
        }
        struct RawRequest: Decodable {
            let clientName: String
            let redirectHost: String
            let devicePub: String
            let expiresMs: Int64

            enum CodingKeys: String, CodingKey {
                case clientName = "client_name"
                case redirectHost = "redirect_host"
                case devicePub = "device_pub"
                case expiresMs = "expires_ms"
            }
        }
        let decoded: RawRequest
        do {
            decoded = try JSONDecoder().decode(RawRequest.self, from: data)
        } catch {
            throw McpGatewayError.malformed("Unexpected MCP gateway response.")
        }
        guard !decoded.devicePub.isEmpty else {
            throw McpGatewayError.malformed("MCP gateway response missing device_pub.")
        }
        return McpConnectRequest(
            gateway: gw,
            requestID: rid,
            clientName: decoded.clientName,
            redirectHost: decoded.redirectHost,
            devicePub: decoded.devicePub,
            expiresMs: decoded.expiresMs
        )
    }

    public struct RawApproveResponse: Sendable {
        public let status: Int
        public let data: Data
    }

    public func submitApproval(
        gateway: String,
        requestID: String,
        code: String,
        label: String,
        machines: [McpApproveMachinePayload],
        session: AccountSession
    ) async throws -> RawApproveResponse {
        guard let gw = McpConnectModel.validateGateway(gateway) else {
            throw McpGatewayError.invalidGateway
        }
        let rid = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(rid) else {
            throw McpGatewayError.invalidRequestID
        }
        struct ApproveBody: Encodable {
            let code: String
            let label: String
            let machines: [McpApproveMachinePayload]
        }
        let (status, data) = try await perform(
            gateway: gw,
            method: "POST",
            path: "/v1/mcp/requests/\(rid)/approve",
            body: ApproveBody(code: code, label: label, machines: machines),
            session: session
        )
        return RawApproveResponse(status: status, data: data)
    }

    public func denyRequest(
        gateway: String,
        requestID: String,
        session: AccountSession
    ) async throws {
        guard let gw = McpConnectModel.validateGateway(gateway) else {
            throw McpGatewayError.invalidGateway
        }
        let rid = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(rid) else {
            throw McpGatewayError.invalidRequestID
        }
        let (status, data) = try await perform(
            gateway: gw,
            method: "POST",
            path: "/v1/mcp/requests/\(rid)/deny",
            body: Optional<EmptyBody>.none,
            session: session
        )
        if status == 200 || status == 409 { return }
        throw Self.mapGatewayError(status: status, data: data)
    }

    public func listConnections(session: AccountSession) async throws -> [McpConnection] {
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "GET",
            path: "/v1/mcp/connections",
            body: Optional<EmptyBody>.none,
            session: session
        )
        guard status == 200 else {
            throw Self.mapGatewayError(status: status, data: data)
        }
        do {
            return try JSONDecoder().decode([McpConnection].self, from: data)
        } catch {
            throw McpGatewayError.malformed("Unexpected MCP gateway connections response.")
        }
    }

    public func renameConnection(cid: String, label: String, session: AccountSession) async throws {
        let cleanCID = cid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(cleanCID) else {
            throw McpGatewayError.invalidConnectionID
        }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty, cleanLabel.count <= McpConnectModel.maxLabelCount else {
            throw McpGatewayError.invalidLabel
        }
        struct RenameBody: Encodable { let label: String }
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "PATCH",
            path: "/v1/mcp/connections/\(cleanCID)",
            body: RenameBody(label: cleanLabel),
            session: session
        )
        guard status == 200 else {
            throw Self.mapGatewayError(status: status, data: data)
        }
    }

    public func deleteConnection(cid: String, session: AccountSession) async throws {
        let cleanCID = cid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(cleanCID) else {
            throw McpGatewayError.invalidConnectionID
        }
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "DELETE",
            path: "/v1/mcp/connections/\(cleanCID)",
            body: Optional<EmptyBody>.none,
            session: session
        )
        if status == 200 || status == 404 { return }
        throw Self.mapGatewayError(status: status, data: data)
    }

    /// Adds machines to a connection, all or none. The gateway takes the same ones twice, so
    /// a lost answer or a server error is asked about once more.
    func addMachines(
        cid: String, machines: [McpApproveMachinePayload], session: AccountSession, mayRetry: Bool = true
    ) async throws {
        struct AddBody: Encodable { let machines: [McpApproveMachinePayload] }
        let status: Int
        let data: Data
        do {
            (status, data) = try await perform(
                gateway: McpConnectModel.gatewayOrigin,
                method: "POST",
                path: try Self.machinesPath(cid: cid),
                body: AddBody(machines: machines),
                session: session
            )
        } catch McpGatewayError.unreachable where mayRetry {
            return try await addMachines(cid: cid, machines: machines, session: session, mayRetry: false)
        }
        if status >= 500, mayRetry {
            return try await addMachines(cid: cid, machines: machines, session: session, mayRetry: false)
        }
        guard status == 200 else { throw Self.mapMachinesError(status: status, data: data) }
    }

    /// Removes one machine from a connection. One already gone counts as removed.
    func removeMachine(cid: String, grantID: String, session: AccountSession) async throws {
        guard McpConnectModel.isValidID(grantID) else { throw McpGatewayError.invalidConnectionID }
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "DELETE",
            path: try Self.machinesPath(cid: cid) + "/\(grantID)",
            body: Optional<EmptyBody>.none,
            session: session
        )
        guard status == 200 else { throw Self.mapMachinesError(status: status, data: data) }
    }

    private static func machinesPath(cid: String) throws -> String {
        guard McpConnectModel.isValidID(cid) else { throw McpGatewayError.invalidConnectionID }
        return "/v1/mcp/connections/\(cid)/machines"
    }

    private static func mapMachinesError(status: Int, data: Data) -> McpGatewayError {
        switch errorCode(data) {
        case "not_found": return .message("This connection no longer exists.")
        case "connection_ended": return .message("This connection has ended.")
        case "duplicate_host": return .message("The connection already has this machine. Close this and try again.")
        case "duplicate_grant": return .message("This machine could not be added. Close this and try again.")
        case "too_many_machines":
            return .message("A connection can have at most \(McpConnectModel.maxMachines) machines.")
        case "last_machine": return .message("This is the connection's last machine. Revoke the connection instead.")
        default: return mapGatewayError(status: status, data: data)
        }
    }

    // MARK: - Invites (`/v1/mcp/invites`: the AI app part of a share link)

    /// Makes an invite nobody can use yet. Its `url` is a secret: never logged, stored or
    /// quoted in an error.
    func createInvite(session: AccountSession) async throws -> McpInviteDraft {
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "POST",
            path: "/v1/mcp/invites",
            body: Optional<EmptyBody>.none,
            session: session
        )
        guard status == 200 else {
            throw Self.mapGatewayError(status: status, data: data)
        }
        guard let draft = try? JSONDecoder().decode(McpInviteDraft.self, from: data),
              McpConnectModel.isValidID(draft.inviteID), !draft.devicePub.isEmpty,
              ShareLinkURL.isInvite(draft.url)
        else {
            throw McpGatewayError.malformed("Unexpected MCP gateway invite response.")
        }
        return draft
    }

    /// Gives the invite its machine and makes its link usable.
    func finishInvite(id: String, label: String, from: String, what: String,
                      machines: [McpApproveMachinePayload], session: AccountSession) async throws {
        struct FinishBody: Encodable {
            let label: String
            let from: String
            let what: String?
            let machines: [McpApproveMachinePayload]
        }
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "PUT",
            path: "/v1/mcp/invites/\(id)",
            body: FinishBody(label: label, from: from, what: what.isEmpty ? nil : what, machines: machines),
            session: session
        )
        guard status == 200 else {
            throw Self.mapGatewayError(status: status, data: data)
        }
    }

    /// The finished invites nobody opened yet, or nil on a gateway from before invites.
    func listInvites(session: AccountSession) async throws -> [McpInvite]? {
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "GET",
            path: "/v1/mcp/invites",
            body: Optional<EmptyBody>.none,
            session: session
        )
        if status == 404 { return nil }
        guard status == 200 else {
            throw Self.mapGatewayError(status: status, data: data)
        }
        do {
            return try JSONDecoder().decode([McpInvite].self, from: data)
        } catch {
            throw McpGatewayError.malformed("Unexpected MCP gateway invites response.")
        }
    }

    /// Withdraws an invite. One already gone or used counts as withdrawn.
    func deleteInvite(id: String, session: AccountSession) async throws {
        guard McpConnectModel.isValidID(id) else {
            throw McpGatewayError.message("That link isn't valid.")
        }
        let (status, data) = try await perform(
            gateway: McpConnectModel.gatewayOrigin,
            method: "DELETE",
            path: "/v1/mcp/invites/\(id)",
            body: Optional<EmptyBody>.none,
            session: session
        )
        if status == 200 || status == 404 { return }
        throw Self.mapGatewayError(status: status, data: data)
    }

    // MARK: - HTTP helper

    private struct EmptyBody: Encodable {}

    private func perform<Body: Encodable>(
        gateway: String,
        method: String,
        path: String,
        body: Body?,
        session: AccountSession
    ) async throws -> (Int, Data) {
        let baseString: String
        if let override = baseURLOverride {
            baseString = override.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        } else {
            baseString = gateway
        }
        guard let url = URL(string: baseString + path) else {
            throw McpGatewayError.invalidGateway
        }
        let encodedBody: Data? = try body.map { try JSONEncoder().encode($0) }
        let clientSession = self.urlSession

        do {
            return try await session.authorized { token in
                var request = URLRequest(url: url)
                request.httpMethod = method
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                if let encodedBody {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = encodedBody
                }
                let data: Data
                let response: URLResponse
                do {
                    (data, response) = try await clientSession.data(for: request)
                } catch {
                    throw McpGatewayError.unreachable(error.localizedDescription)
                }
                guard let http = response as? HTTPURLResponse else {
                    throw McpGatewayError.unreachable("No HTTP response")
                }
                if data.count > McpConnectModel.maxResponseBytes {
                    throw McpGatewayError.responseTooLarge
                }
                if http.statusCode == 401 {
                    // Signal `AccountSession.authorized` to single-flight refresh and retry once.
                    throw AccountError.refused(status: 401, code: "invalid_token")
                }
                return (http.statusCode, data)
            }
        } catch AccountError.signedOut {
            throw McpGatewayError.signedOut
        } catch let error as AccountError where error.rejectsAccessToken {
            throw McpGatewayError.unauthorized
        }
    }

    private static func errorCode(_ data: Data) -> String? {
        struct ErrorBody: Decodable { let error: String? }
        return (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error
    }

    public static func mapGatewayError(status: Int, data: Data) -> McpGatewayError {
        switch status {
        case 401: return .unauthorized
        case 404: return .notFound
        case 409: return .conflict
        case 429: return .rateLimited
        default: return .serverError(status: status, code: errorCode(data))
        }
    }
}

/// A new gateway invite, before it is finished.
struct McpInviteDraft: Decodable, Sendable {
    let inviteID: String
    let devicePub: String
    let url: String

    enum CodingKeys: String, CodingKey {
        case inviteID = "invite_id"
        case devicePub = "device_pub"
        case url
    }
}

/// A finished gateway invite nobody opened yet.
struct McpInvite: Decodable, Sendable {
    let inviteID: String
    let label: String
    let machines: [McpConnectionMachine]
    let createdMs: Int64
    let expiresMs: Int64

    enum CodingKeys: String, CodingKey {
        case inviteID = "invite_id"
        case label, machines
        case createdMs = "created_ms"
        case expiresMs = "expires_ms"
    }
}

// MARK: - Machine connection abstraction & coordinator

/// A live connection to one saved owner machine, closed when the caller finishes.
public struct McpMachineLink: Sendable {
    public let client: HerdrClient
    public let close: @Sendable () async -> Void

    public init(client: HerdrClient, close: @escaping @Sendable () async -> Void) {
        self.client = client
        self.close = close
    }
}

/// One saved owner machine available for MCP grants.
public struct McpConnectMachine: Sendable {
    public let id: String
    public let label: String
    /// The machine's install ID when this device already knows it, so that the same machine
    /// seen through another one is recognized even while this one is offline.
    public let originMachineID: String?
    public let open: @Sendable () async throws -> McpMachineLink
    /// Set for a machine reached through the saved one that `open` connects to: the
    /// `machine` that one routes `mcp.grant.*` calls to.
    private(set) var innerID: String?

    public init(
        id: String,
        label: String,
        originMachineID: String? = nil,
        open: @escaping @Sendable () async throws -> McpMachineLink
    ) {
        self.id = id
        self.label = label
        self.originMachineID = originMachineID
        self.open = open
    }

    func behind(innerID: String, label: String, originMachineID: String? = nil) -> McpConnectMachine {
        var inner = McpConnectMachine(
            id: McpMachineID.encode(hub: id, inner: innerID),
            label: label, originMachineID: originMachineID, open: open
        )
        inner.innerID = innerID
        return inner
    }
}

/// Live agent allowlist state for one machine in Settings › Edit agents: a machine of the
/// connection, or one that could be added to it.
public struct McpMachineGrantEditState: Identifiable, Equatable, Sendable {
    /// Stays the same when an offered machine gets its grant.
    public let id: String
    /// Both empty while the machine is only offered.
    public fileprivate(set) var hostID: String
    public fileprivate(set) var grantID: String
    /// nil when the connection's machine could not be reached.
    public let machineID: String?
    public let machineLabel: String
    public fileprivate(set) var agents: [McpConnectAgent]
    /// Agents of this machine left out of `agents` because they sleep (archived).
    public let asleep: Int
    public fileprivate(set) var grantedTerminalIDs: Set<String>
    public fileprivate(set) var grantedTargets: [McpAgentTarget]
    public fileprivate(set) var baselineUncertain: Bool
    public let error: String?
    /// The connected app's key, as this machine's grant names it or a new one must.
    let devicePub: String?
    /// Every machine this device can see was asked, and none has this grant.
    fileprivate var isNowhere = false

    public init(
        hostID: String,
        grantID: String,
        machineID: String?,
        machineLabel: String,
        agents: [McpConnectAgent],
        grantedTerminalIDs: Set<String>,
        grantedTargets: [McpAgentTarget]? = nil,
        baselineUncertain: Bool = false,
        asleep: Int = 0,
        error: String? = nil,
        devicePub: String? = nil
    ) {
        self.id = "\(hostID):\(grantID)"
        self.hostID = hostID
        self.grantID = grantID
        self.machineID = machineID
        self.machineLabel = machineLabel
        self.agents = agents
        self.asleep = asleep
        self.grantedTerminalIDs = grantedTerminalIDs
        self.grantedTargets = grantedTargets ?? grantedTerminalIDs.sorted().map { McpAgentTarget(terminalID: $0) }
        self.baselineUncertain = baselineUncertain
        self.error = error
        self.devicePub = devicePub
    }

    /// A machine the connection does not have, offered with nothing ticked.
    public init(offering entry: McpConnectMachineAgents, devicePub: String) {
        self.id = entry.machineID
        self.hostID = ""
        self.grantID = ""
        self.machineID = entry.machineID
        self.machineLabel = entry.machineLabel
        self.agents = entry.agents
        self.asleep = entry.asleep
        self.grantedTerminalIDs = []
        self.grantedTargets = []
        self.baselineUncertain = false
        self.error = entry.unavailableNote
        self.devicePub = devicePub
    }

    public var isOffer: Bool { grantID.isEmpty }
    public var isEditable: Bool { machineID != nil && error == nil }
    /// The connection still names this machine, which no longer has the grant.
    var isRevokedThere: Bool { !isOffer && machineID != nil && error != nil }
    public var asleepNote: String? { McpConnectModel.asleepNote(asleep) }

    /// True when `selected` differs from the last confirmed grant or the previous update failed/was unanswered.
    public func needsSave(selected: Set<String>) -> Bool {
        baselineUncertain || selected != grantedTerminalIDs
    }

    /// Returns a copy whose baseline matches the grant returned by `mcp.grant.update`.
    public func applyingUpdatedGrant(_ grant: McpGrantInfo) -> McpMachineGrantEditState {
        var updated = self
        updated.setGranted(grant.agents)
        return updated
    }

    /// Returns a copy of an offered machine that now has this grant for `targets`.
    public func applyingCreatedGrant(
        hostID: String, grantID: String, targets: [McpAgentTarget]
    ) -> McpMachineGrantEditState {
        var updated = self
        updated.hostID = hostID
        updated.grantID = grantID
        updated.setGranted(targets)
        return updated
    }

    private mutating func setGranted(_ targets: [McpAgentTarget]) {
        grantedTerminalIDs = Set(targets.map(\.terminalID))
        grantedTargets = targets
        baselineUncertain = false
    }

    /// Returns a copy marked uncertain after a failed or unanswered update so the next Save will not skip it.
    public func markingBaselineUncertain() -> McpMachineGrantEditState {
        var updated = self
        updated.baselineUncertain = true
        return updated
    }
}

/// Orchestrates MCP connect approval, grant rollback, agent editing, and fail-closed revocation
/// across saved owner machines and the MCP gateway (mirrors desktop `desk_mcp_connect.go`).
public actor McpConnectCoordinator {
    public let gateway: McpGatewayClient
    public let machineTimeout: TimeInterval
    private var hostMachineCache: [String: String] = [:]
    /// Labels of machines behind a saved one, by combined ID.
    private var innerLabels: [String: String] = [:]
    /// Install IDs of machines, by saved or combined ID.
    private var knownOrigins: [String: String] = [:]
    private let pendingAdds: any McpPendingAddStore
    private var savingEdits = false
    /// Takes back what broken adds left. Never runs beside a save, whose new grant the
    /// gateway does not list yet.
    private var sweep: Task<Void, Never>?

    public init(
        gateway: McpGatewayClient = McpGatewayClient(),
        machineTimeout: TimeInterval = 20,
        pendingAdds: any McpPendingAddStore = InMemoryMcpPendingAddStore()
    ) {
        self.gateway = gateway
        self.machineTimeout = machineTimeout
        self.pendingAdds = pendingAdds
    }

    private func rememberHostMachine(hostID: String, machineID: String) {
        guard !hostID.isEmpty, !machineID.isEmpty else { return }
        hostMachineCache[hostID] = machineID
    }

    /// Clears what was remembered about machines (called on sign-out).
    public func clearCache() {
        hostMachineCache.removeAll()
        innerLabels.removeAll()
        knownOrigins.removeAll()
    }

    /// The saved machine with this ID, or the one behind a saved machine that it names.
    private func machine(_ id: String, in saved: [McpConnectMachine]) -> McpConnectMachine? {
        if let direct = saved.first(where: { $0.id == id }) { return direct }
        guard let (hubID, innerID) = McpMachineID.parse(id),
              let hub = saved.first(where: { $0.id == hubID }) else { return nil }
        return hub.behind(innerID: innerID, label: innerLabels[id] ?? innerID)
    }

    /// Lists the active agents of every saved machine, each followed by the machines seen
    /// through it. A machine that cannot share is listed with the reason. The same machine
    /// (by install ID) is listed once, preferring the saved entry, then one that can share.
    public func listAgents(machines: [McpConnectMachine]) async -> [McpConnectMachineAgents] {
        let timeout = machineTimeout
        let listings = await withTaskGroup(of: (Int, MachineListing).self) { group in
            for (index, machine) in machines.enumerated() {
                group.addTask { (index, await Self.listAgentsOnMachine(machine, timeout: timeout)) }
            }
            var indexed: [(Int, MachineListing)] = []
            for await entry in group { indexed.append(entry) }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }

        var seen: Set<String> = []
        for (machine, listing) in zip(machines, listings) {
            if let origin = listing.originMachineID { knownOrigins[machine.id] = origin }
            if let origin = knownOrigins[machine.id] ?? machine.originMachineID { seen.insert(origin) }
        }
        let shareable = Set(listings.flatMap(\.behind)
            .filter { $0.entry.unavailable == nil }.compactMap(\.originMachineID))
        var result: [McpConnectMachineAgents] = []
        for listing in listings {
            result.append(listing.entry)
            for inner in listing.behind {
                if let origin = inner.originMachineID {
                    knownOrigins[inner.entry.machineID] = origin
                    if inner.entry.unavailable != nil, shareable.contains(origin) { continue }
                    guard seen.insert(origin).inserted else { continue }
                }
                innerLabels[inner.entry.machineID] = inner.entry.machineLabel
                result.append(inner.entry)
            }
        }
        return result
    }

    private static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T,
        late: @escaping @Sendable (Result<T, Error>) async -> Void = { _ in }
    ) async throws -> T {
        try await WebAccessApproval.withDeadline(seconds, operation, late: late)
    }

    private static func daemonHostID(from client: HerdrClient, timeout: TimeInterval) async throws -> String {
        let info = try await withTimeout(timeout, {
            try await client.ownerAccessInfo()
        })
        guard !info.hostID.isEmpty else {
            throw McpGatewayError.malformed("machine returned an empty host ID")
        }
        return info.hostID
    }

    private struct MachineListing: Sendable {
        let entry: McpConnectMachineAgents
        var originMachineID: String?
        var behind: [MachineListing] = []

        init(_ machine: McpConnectMachine, unavailable: McpMachineUnavailable) {
            entry = McpConnectMachineAgents(
                machineID: machine.id, machineLabel: machine.label, agents: [], unavailable: unavailable)
            originMachineID = machine.originMachineID
        }

        /// A machine that can share, with its agents from the list of the machine that answered.
        init(_ machine: McpConnectMachine, listed: [AgentInfo], grants: [McpGrantInfo]? = nil) {
            var entry = McpConnectMachineAgents(
                machineID: machine.id, machineLabel: machine.label,
                agents: McpConnectModel.localActiveAgents(from: listed, machine: machine.innerID),
                asleep: McpConnectModel.asleepCount(in: listed, machine: machine.innerID))
            entry.grants = grants
            self.entry = entry
            originMachineID = machine.originMachineID
        }
    }

    private static func listAgentsOnMachine(
        _ machine: McpConnectMachine,
        timeout: TimeInterval
    ) async -> MachineListing {
        guard let link = try? await withTimeout(timeout, { try await machine.open() }, late: {
            if case .success(let l) = $0 { await l.close() }
        }) else {
            return MachineListing(machine, unavailable: .unreachable)
        }
        defer { Task { await link.close() } }
        guard let (_, caps) = try? await withTimeout(timeout, {
            try await link.client.serverVersionAndCapabilities()
        }) else {
            return MachineListing(machine, unavailable: .unreachable)
        }
        let listed = try? await withTimeout(timeout, {
            try await link.client.agentListing()
        })
        guard caps?.mcpGrants == true, let listed else {
            var listing = MachineListing(machine, unavailable: caps?.mcpGrants == true ? .unreachable : .needsUpdate)
            listing.originMachineID = listed?.originMachineID ?? machine.originMachineID
            return listing
        }
        var listing = MachineListing(machine, listed: listed.agents)
        listing.originMachineID = listed.originMachineID ?? machine.originMachineID
        let behind = await machinesBehind(machine, listed: listed.agents, client: link.client, timeout: timeout)
        listing.behind = await withTaskGroup(of: (Int, MachineListing).self) { group in
            for (index, inner) in behind.enumerated() {
                group.addTask {
                    guard !inner.offline else {
                        return (index, MachineListing(inner.machine, unavailable: .unreachable))
                    }
                    return (index, await listMachineBehind(
                        inner.machine, listed: listed.agents, client: link.client, timeout: timeout))
                }
            }
            var indexed: [(Int, MachineListing)] = []
            for await entry in group { indexed.append(entry) }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return listing
    }

    private struct BehindMachine: Sendable {
        let machine: McpConnectMachine
        let offline: Bool
    }

    /// The machines `hub` routes calls to: those with agents in its list, plus its saved ones
    /// that run no agents (they can still hold a grant).
    private static func machinesBehind(
        _ hub: McpConnectMachine,
        listed: [AgentInfo],
        client: HerdrClient,
        timeout: TimeInterval
    ) async -> [BehindMachine] {
        let saved = ((try? await withTimeout(timeout, { try await client.machineStatuses() })) ?? [])
            .filter { $0.savedState != "disabled" }
        let peers = PeerSummary.peerSummaries(from: listed)
        let offline = Set(peers.filter { $0.reachability == .offline }.map(\.alias))
            .union(saved.filter { $0.federationReachability == "unreachable" }.map(\.profileID))
        return GuestMachine.directory(localLabel: hub.label, savedMachines: saved, agentPeers: peers).compactMap { peer in
            guard let alias = peer.alias, !alias.isEmpty else { return nil }
            let origin = listed.first { $0.machineID == alias && $0.originMachineID != nil }?.originMachineID
                ?? saved.first { $0.profileID == alias }?.validatedMachineID
            return BehindMachine(
                machine: hub.behind(innerID: alias, label: peer.label, originMachineID: origin),
                offline: offline.contains(alias)
            )
        }
    }

    /// A machine behind another does not report its capabilities, so ask it for its grants.
    private static func listMachineBehind(
        _ inner: McpConnectMachine,
        listed: [AgentInfo],
        client: HerdrClient,
        timeout: TimeInterval
    ) async -> MachineListing {
        do {
            let answer = try await withTimeout(timeout, { try await client.mcpGrantList(machine: inner.innerID) })
            return MachineListing(inner, listed: listed, grants: answer.grants)
        } catch let api as APIError where ["unsupported", "federation_protocol_mismatch"].contains(api.code)
            || HerdrClient.isUnknownMethod(api, "mcp.grant.list") {
            return MachineListing(inner, unavailable: .needsUpdate)
        } catch {
            return MachineListing(inner, unavailable: .unreachable)
        }
    }

    private struct CreatedGrant: Sendable {
        let machine: McpConnectMachine
        let grantID: String
    }

    /// What came of asking one machine for a grant.
    enum GrantAttempt: Sendable {
        case created(McpGrantCreated)
        case unreachable(Error)
        case unsupported
        /// `cleanup` says what could not be taken back when the grant may exist anyway.
        case failed(Error, cleanup: String?)
    }

    /// Opens `machine` and creates one grant there. When the answer is lost, looks for the
    /// grant and revokes it.
    private static func attemptGrant(
        on machine: McpConnectMachine,
        label: String,
        devicePub: String,
        targets: [McpAgentTarget],
        timeout: TimeInterval
    ) async -> GrantAttempt {
        let link: McpMachineLink
        do {
            link = try await withTimeout(timeout, { try await machine.open() }, late: {
                if case .success(let l) = $0 { await l.close() }
            })
        } catch {
            return .unreachable(error)
        }
        let caps: ServerCapabilities?
        do {
            (_, caps) = try await withTimeout(timeout, {
                try await link.client.serverVersionAndCapabilities()
            })
        } catch {
            await link.close()
            return .failed(error, cleanup: nil)
        }
        guard caps?.mcpGrants == true else {
            await link.close()
            return .unsupported
        }
        let failure: Error
        let uncertain: Bool
        do {
            let created = try await withTimeout(timeout, {
                try await link.client.mcpGrantCreate(McpGrantCreateParams(
                    label: label,
                    devicePub: devicePub,
                    agents: targets,
                    machineLabel: machine.label,
                    machine: machine.innerID
                ))
            }, late: { late in
                // If the grant completed after the deadline, revoke it before closing the link.
                if case .success(let res) = late {
                    _ = try? await withTimeout(timeout, {
                        try await link.client.mcpGrantRevoke(grantID: res.grantID, machine: machine.innerID)
                    })
                }
                await link.close()
            })
            await link.close()
            return .created(created)
        } catch let api as APIError {
            // herdr answered with an error: no grant was created, unless the machine in
            // between lost the other one after passing the call on.
            await link.close()
            uncertain = ["delivery_unknown", "stale_peer_generation"].contains(api.code)
            failure = api
        } catch WebAccessApproval.Failure.timedOut {
            // Keep link open so the `late` closure can revoke and close if a reply arrives.
            uncertain = true
            failure = WebAccessApproval.Failure.timedOut
        } catch {
            // Transport failed after sending create: the grant may have been stored.
            await link.close()
            uncertain = true
            failure = error
        }
        let cleanup = uncertain
            ? await rollbackUncertainGrant(machine: machine, devicePub: devicePub, timeout: timeout) : nil
        return .failed(failure, cleanup: cleanup)
    }

    /// Why a machine has no grant, and what could not be taken back there.
    private struct GrantProblem: Error {
        let message: String
        var cleanup: String?
    }

    private static func createGrant(
        on machine: McpConnectMachine,
        label: String,
        devicePub: String,
        targets: [McpAgentTarget],
        timeout: TimeInterval
    ) async throws -> McpGrantCreated {
        switch await attemptGrant(
            on: machine, label: label, devicePub: devicePub, targets: targets, timeout: timeout
        ) {
        case .created(let grant):
            return grant
        case .unreachable(let error):
            throw GrantProblem(
                message: "Couldn't reach \(machine.label): \(McpConnectModel.describeError(error))")
        case .unsupported:
            throw GrantProblem(message: "\(machine.label) does not support MCP grants; update herdr.")
        case .failed(let error, let cleanup):
            throw GrantProblem(
                message: "Couldn't create grant on \(machine.label): \(McpConnectModel.describeError(error))",
                cleanup: cleanup)
        }
    }

    // MARK: - Share links (see `ShareLinks`)

    /// Creates the grant of a share link on a saved machine, or on the one behind it that
    /// `innerID` names. `label` is the machine's name for the person.
    func createShareGrant(
        on saved: McpConnectMachine,
        innerID: String?,
        label: String,
        person: String,
        devicePub: String,
        targets: [McpAgentTarget]
    ) async -> GrantAttempt {
        let machine = innerID.map { saved.behind(innerID: $0, label: label) }
            ?? McpConnectMachine(id: saved.id, label: label, originMachineID: saved.originMachineID, open: saved.open)
        let attempt = await Self.attemptGrant(
            on: machine, label: person, devicePub: devicePub, targets: targets, timeout: machineTimeout)
        if case .created(let grant) = attempt {
            rememberHostMachine(hostID: grant.hostID, machineID: machine.id)
            if innerID != nil { innerLabels[machine.id] = label }
        }
        return attempt
    }

    /// Revokes one grant of a share link where it was made. Returns why it could not; a grant
    /// already gone counts as revoked.
    func revokeShareGrant(
        hostID: String,
        grantID: String,
        machineID: String,
        label: String,
        saved: [McpConnectMachine]
    ) async -> String? {
        rememberHostMachine(hostID: hostID, machineID: machineID)
        return await revokeGrantOnMachines(
            McpConnectionMachine(hostID: hostID, machineLabel: label, grantID: grantID, agentCount: 0), saved: saved)
    }

    /// Tells the coordinator where grants live. After a restart only the share records know
    /// the machines behind others.
    func rememberShareMachines(_ machineIDs: [String: String]) {
        for (hostID, machineID) in machineIDs where hostMachineCache[hostID] == nil {
            rememberHostMachine(hostID: hostID, machineID: machineID)
        }
    }

    /// Creates per-machine MCP grants and submits approval to the gateway.
    /// On any non-200 failure, revokes every grant created in this call and reports any cleanup failure.
    public func approve(
        gateway gatewayURL: String,
        requestID: String,
        code: String,
        label: String,
        devicePub: String,
        selections: [McpConnectSelection],
        machines: [McpConnectMachine],
        session: AccountSession
    ) async throws -> McpConnectApproveResult {
        guard let gw = McpConnectModel.validateGateway(gatewayURL) else {
            throw McpGatewayError.invalidGateway
        }
        let rid = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(rid) else {
            throw McpGatewayError.invalidRequestID
        }
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCode.isEmpty else {
            throw McpGatewayError.message("Enter the code shown on the AI app's authorization page.")
        }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty, cleanLabel.count <= McpConnectModel.maxLabelCount else {
            throw McpGatewayError.message("Enter a connection label (1 to 64 characters).")
        }
        let cleanPub = devicePub.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPub.isEmpty else {
            throw McpGatewayError.message("Connection request is missing device public key.")
        }

        struct ChosenMachine: Sendable {
            let machine: McpConnectMachine
            let targets: [McpAgentTarget]
        }
        var chosen: [ChosenMachine] = []
        var seenMachines: Set<String> = []
        for selection in selections {
            guard !selection.agents.isEmpty, !seenMachines.contains(selection.machineID) else { continue }
            guard let machine = machine(selection.machineID, in: machines) else {
                throw McpGatewayError.message("Saved machine \"\(selection.machineID)\" not found.")
            }
            var seenAgents: Set<String> = []
            var targets: [McpAgentTarget] = []
            for tid in selection.agents {
                let clean = tid.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, seenAgents.insert(clean).inserted else { continue }
                targets.append(McpAgentTarget(terminalID: clean))
            }
            guard !targets.isEmpty else { continue }
            seenMachines.insert(selection.machineID)
            chosen.append(ChosenMachine(machine: machine, targets: targets))
        }
        guard !chosen.isEmpty else {
            throw McpGatewayError.message("Select at least one agent to share.")
        }
        guard chosen.count <= McpConnectModel.maxMachines else {
            throw McpGatewayError.message("Select at most \(McpConnectModel.maxMachines) machines.")
        }

        var created: [CreatedGrant] = []
        var payloads: [McpApproveMachinePayload] = []
        let timeout = machineTimeout

        for item in chosen {
            do {
                let res = try await Self.createGrant(
                    on: item.machine, label: cleanLabel, devicePub: cleanPub, targets: item.targets, timeout: timeout)
                created.append(CreatedGrant(machine: item.machine, grantID: res.grantID))
                rememberHostMachine(hostID: res.hostID, machineID: item.machine.id)
                payloads.append(McpApproveMachinePayload(
                    grant: res, machineLabel: item.machine.label, targetCount: item.targets.count))
            } catch let problem as GrantProblem {
                throw Self.wrapRollback(
                    problem.message, rollback: problem.cleanup, await rollbackCreatedGrants(created))
            }
        }

        let raw: McpGatewayClient.RawApproveResponse
        do {
            raw = try await gateway.submitApproval(
                gateway: gw,
                requestID: rid,
                code: cleanCode,
                label: cleanLabel,
                machines: payloads,
                session: session
            )
        } catch {
            let rb = await rollbackCreatedGrants(created)
            throw Self.wrapRollback(McpConnectModel.describeError(error), rollback: rb)
        }

        if raw.status == 200 {
            return McpConnectApproveResult(approved: true)
        }

        // Any non-200 outcome did not approve the request; revoke all created grants.
        let rb = await rollbackCreatedGrants(created)

        if raw.status == 403 {
            struct WrongCodeBody: Decodable {
                let error: String?
                let attemptsLeft: Int?
                enum CodingKeys: String, CodingKey {
                    case error
                    case attemptsLeft = "attempts_left"
                }
            }
            if let wrong = try? JSONDecoder().decode(WrongCodeBody.self, from: raw.data),
               wrong.error == "wrong_code" {
                let left = wrong.attemptsLeft ?? 0
                return McpConnectApproveResult(
                    approved: false,
                    wrongCode: true,
                    attemptsLeft: left,
                    denied: left <= 0,
                    problem: rb
                )
            }
        }
        if raw.status == 409 {
            var problem = "This connection request is no longer pending."
            if let rb { problem = "\(problem) (\(rb))" }
            return McpConnectApproveResult(
                approved: false,
                notPending: true,
                problem: problem
            )
        }
        if raw.status == 400 {
            throw Self.wrapRollback("Check the code and try again.", rollback: rb)
        }
        let mapped = McpGatewayClient.mapGatewayError(status: raw.status, data: raw.data)
        throw Self.wrapRollback(mapped.localizedDescription, rollback: rb)
    }

    private func rollbackCreatedGrants(_ created: [CreatedGrant]) async -> String? {
        guard !created.isEmpty else { return nil }
        let timeout = machineTimeout
        let failures: [String] = await withTaskGroup(of: (Int, String?).self) { group in
            for (index, item) in created.enumerated() {
                group.addTask {
                    let msg = await Self.rollbackOne(item, timeout: timeout)
                    return (index, msg)
                }
            }
            var indexed: [(Int, String)] = []
            for await (index, msg) in group {
                if let msg { indexed.append((index, msg)) }
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
        guard !failures.isEmpty else { return nil }
        return "cleanup failed: \(failures.joined(separator: "; "))"
    }

    private static func rollbackOne(_ item: CreatedGrant, timeout: TimeInterval) async -> String? {
        let link: McpMachineLink
        do {
            link = try await withTimeout(timeout, { try await item.machine.open() }, late: {
                if case .success(let l) = $0 { await l.close() }
            })
        } catch {
            return "couldn't revoke grant \(item.grantID) on \(item.machine.label) (\(McpConnectModel.describeError(error)))"
        }
        defer { Task { await link.close() } }
        do {
            _ = try await withTimeout(timeout, {
                try await link.client.mcpGrantRevoke(grantID: item.grantID, machine: item.machine.innerID)
            })
            return nil
        } catch let api as APIError where api.code == "mcp_grant_not_found" {
            return nil
        } catch {
            return "couldn't revoke grant \(item.grantID) on \(item.machine.label) (\(McpConnectModel.describeError(error)))"
        }
    }

    /// Looks up any active grants created for `devicePub` on a machine whose `mcp.grant.create`
    /// got no answer, and revokes them. Returns a failure description naming the machine if
    /// verification or revocation could not be completed.
    private static func rollbackUncertainGrant(
        machine: McpConnectMachine,
        devicePub: String,
        timeout: TimeInterval
    ) async -> String? {
        let (found, problem) = await revokeGrants(
            on: machine, devicePub: devicePub, exceptListed: [], timeout: timeout)
        if found || problem != nil { return problem }
        return "cleanup uncertain on \(machine.label): no matching grant was listed yet, so access may still have been granted on \(machine.label)"
    }

    /// Revokes the live grants for `devicePub` on a machine that are not in `listed`. Returns
    /// whether there were any, and what could not be verified or revoked.
    private static func revokeGrants(
        on machine: McpConnectMachine,
        devicePub: String,
        exceptListed listed: Set<String>,
        timeout: TimeInterval
    ) async -> (found: Bool, problem: String?) {
        let link: McpMachineLink
        do {
            link = try await withTimeout(timeout, { try await machine.open() }, late: {
                if case .success(let l) = $0 { await l.close() }
            })
        } catch {
            return (false, "cleanup uncertain on \(machine.label): couldn't verify grant (\(McpConnectModel.describeError(error)))")
        }
        defer { Task { await link.close() } }
        let there: McpGrantList
        do {
            there = try await withTimeout(timeout, {
                try await link.client.mcpGrantList(machine: machine.innerID)
            })
        } catch {
            return (false, "cleanup uncertain on \(machine.label): couldn't list grants (\(McpConnectModel.describeError(error)))")
        }
        let matching = there.grants.filter {
            !$0.revoked && $0.devicePub == devicePub && !listed.contains($0.grantID)
        }
        var revokeFailures: [String] = []
        for grant in matching {
            do {
                _ = try await withTimeout(timeout, {
                    try await link.client.mcpGrantRevoke(grantID: grant.grantID, machine: machine.innerID)
                })
            } catch let api as APIError where api.code == "mcp_grant_not_found" {
                continue
            } catch {
                revokeFailures.append("\(grant.grantID) (\(McpConnectModel.describeError(error)))")
            }
        }
        guard revokeFailures.isEmpty else {
            return (true, "cleanup failed on \(machine.label): couldn't revoke \(revokeFailures.joined(separator: ", "))")
        }
        return (!matching.isEmpty, nil)
    }

    private static func wrapRollback(_ message: String, rollback: String?...) -> McpGatewayError {
        let failures = rollback.compactMap { $0 }
        return .message(failures.isEmpty ? message : "\(message) (\(failures.joined(separator: "; ")))")
    }

    // MARK: - Shared owning-machine lookup (used by revoke & edit)

    private enum GrantMachineLookup<Value: Sendable>: Sendable {
        case found(machine: McpConnectMachine, value: Value)
        case confirmedAbsent(machine: McpConnectMachine)
        case failed(displayName: String, reasons: [String])
        case notSaved(displayName: String)
    }

    /// Walks saved machines in cached-first order, then the machines behind them: opens each
    /// link, checks `mcp_grants` capability, and runs `operation` until one machine has the
    /// grant or is confirmed to be the owner without it (`lookUpGrant`).
    private func findGrantOwner<Value: Sendable>(
        for gm: McpConnectionMachine,
        saved: [McpConnectMachine],
        fallbackLabel: String,
        operation: @Sendable (McpConnectMachine, HerdrClient, TimeInterval) async throws -> Value?
    ) async -> GrantMachineLookup<Value> {
        let trimmedLabel = gm.machineLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = trimmedLabel.isEmpty
            ? (gm.hostID.isEmpty ? fallbackLabel : gm.hostID)
            : trimmedLabel

        let cachedID = hostMachineCache[gm.hostID]
        let candidates: [McpConnectMachine]
        if let cachedID,
           let cached = machine(cachedID, in: saved) {
            candidates = [cached] + saved.filter { $0.id != cachedID }
        } else {
            candidates = saved
        }

        let timeout = machineTimeout
        var failed: [String] = []
        var hubs: [(machine: McpConnectMachine, link: McpMachineLink)] = []
        // The machines behind a hub are asked over its link, so links stay open until the end.
        var opened: [McpMachineLink] = []
        defer {
            let links = opened
            Task { for link in links { await link.close() } }
        }
        for machine in candidates {
            let link: McpMachineLink
            do {
                link = try await Self.withTimeout(timeout, { try await machine.open() }, late: {
                    if case .success(let l) = $0 { await l.close() }
                })
            } catch {
                failed.append("\(machine.label) (\(McpConnectModel.describeError(error)))")
                continue
            }
            opened.append(link)
            do {
                let (_, caps) = try await Self.withTimeout(timeout, {
                    try await link.client.serverVersionAndCapabilities()
                })
                guard caps?.mcpGrants == true else {
                    failed.append("\(machine.label) (does not support MCP grants)")
                    continue
                }
                if machine.innerID == nil { hubs.append((machine, link)) }
                if let outcome = try await lookUpGrant(
                    for: gm, on: machine, client: link.client, timeout: timeout, operation: operation) {
                    return outcome
                }
            } catch {
                failed.append("\(machine.label) (\(McpConnectModel.describeError(error)))")
            }
        }

        for (hub, link) in hubs {
            let listed: [AgentInfo]
            do {
                listed = try await Self.withTimeout(timeout, { try await link.client.agentList() })
            } catch {
                failed.append("\(hub.label) (\(McpConnectModel.describeError(error)))")
                continue
            }
            for inner in await Self.machinesBehind(hub, listed: listed, client: link.client, timeout: timeout)
            where inner.machine.id != cachedID {
                innerLabels[inner.machine.id] = inner.machine.label
                guard !inner.offline else {
                    failed.append("\(inner.machine.label) (not reachable)")
                    continue
                }
                do {
                    if let outcome = try await lookUpGrant(
                        for: gm, on: inner.machine, client: link.client, timeout: timeout, operation: operation) {
                        return outcome
                    }
                } catch {
                    failed.append("\(inner.machine.label) (\(McpConnectModel.describeError(error)))")
                }
            }
        }

        if !failed.isEmpty {
            return .failed(displayName: displayName, reasons: failed)
        }
        return .notSaved(displayName: displayName)
    }

    /// Runs `operation` on one machine. When it returns `nil`, verifies the live
    /// `owner_access.info` `host_id` to distinguish confirmed absence on the owning machine
    /// from another machine (evicting a stale cache entry), for which this returns `nil`.
    private func lookUpGrant<Value: Sendable>(
        for gm: McpConnectionMachine,
        on machine: McpConnectMachine,
        client: HerdrClient,
        timeout: TimeInterval,
        operation: @Sendable (McpConnectMachine, HerdrClient, TimeInterval) async throws -> Value?
    ) async throws -> GrantMachineLookup<Value>? {
        if let value = try await operation(machine, client, timeout) {
            rememberHostMachine(hostID: gm.hostID, machineID: machine.id)
            return .found(machine: machine, value: value)
        }
        // `owner_access.info` is not routed to a machine behind another, so there only the
        // host ID it gave earlier can show that it is the owner.
        guard machine.innerID == nil else {
            return hostMachineCache[gm.hostID] == machine.id ? .confirmedAbsent(machine: machine) : nil
        }
        let actualHostID = try await Self.daemonHostID(from: client, timeout: timeout)
        rememberHostMachine(hostID: actualHostID, machineID: machine.id)
        if actualHostID == gm.hostID {
            return .confirmedAbsent(machine: machine)
        }
        if hostMachineCache[gm.hostID] == machine.id {
            hostMachineCache.removeValue(forKey: gm.hostID)
        }
        return nil
    }

    // MARK: - Revoke (fail-closed: revoke herdr grants BEFORE gateway DELETE)

    /// Revokes each machine's herdr MCP grant first, then deletes the connection on the gateway.
    /// If any machine's grant cannot be revoked or confirmed absent on the owning host_id, throws
    /// naming the machine(s) and skips the gateway DELETE so the user can retry.
    public func revokeConnection(
        cid: String,
        connectionMachines: [McpConnectionMachine],
        savedMachines: [McpConnectMachine],
        session: AccountSession
    ) async throws {
        let cleanCID = cid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard McpConnectModel.isValidID(cleanCID) else {
            throw McpGatewayError.invalidConnectionID
        }

        var failed: [String] = []
        for gm in connectionMachines {
            if let err = await revokeGrantOnMachines(gm, saved: savedMachines) {
                failed.append(err)
            }
        }
        if !failed.isEmpty {
            throw McpGatewayError.message(
                "Couldn't revoke access on \(failed.joined(separator: "; ")); connection was kept so you can retry."
            )
        }
        try await gateway.deleteConnection(cid: cleanCID, session: session)
    }

    private func revokeGrantOnMachines(
        _ gm: McpConnectionMachine,
        saved: [McpConnectMachine]
    ) async -> String? {
        guard !gm.grantID.isEmpty else { return nil }
        let grantID = gm.grantID
        let outcome: GrantMachineLookup<Bool> = await findGrantOwner(
            for: gm,
            saved: saved,
            fallbackLabel: "machine"
        ) { machine, client, timeout in
            do {
                _ = try await Self.withTimeout(timeout, {
                    try await client.mcpGrantRevoke(grantID: grantID, machine: machine.innerID)
                })
                return true
            } catch let api as APIError where api.code == "mcp_grant_not_found" {
                return nil
            }
        }
        switch outcome {
        case .found, .confirmedAbsent:
            return nil
        case .failed(let displayName, let reasons):
            return "\(displayName) (\(reasons.joined(separator: "; ")))"
        case .notSaved(let displayName):
            return "\(displayName) (not saved on this device)"
        }
    }

    // MARK: - Edit agents in place (`mcp.grant.list` + `mcp.grant.update`)

    /// Loads current granted agents and active local agents for each machine in a connection.
    public func loadGrantEditState(
        connectionMachines: [McpConnectionMachine],
        savedMachines: [McpConnectMachine]
    ) async -> [McpMachineGrantEditState] {
        var states: [McpMachineGrantEditState] = []
        for gm in connectionMachines {
            let state = await loadSingleGrantEditState(gm, saved: savedMachines)
            states.append(state)
        }
        return states
    }

    private func loadSingleGrantEditState(
        _ gm: McpConnectionMachine,
        saved: [McpConnectMachine]
    ) async -> McpMachineGrantEditState {
        struct LoadedGrant: Sendable {
            let grant: McpGrantInfo
            var agents: [McpConnectAgent] = []
            var asleep = 0
        }
        let grantID = gm.grantID
        let outcome: GrantMachineLookup<LoadedGrant> = await findGrantOwner(
            for: gm,
            saved: saved,
            fallbackLabel: "This machine"
        ) { machine, client, timeout in
            let grantList = try await Self.withTimeout(timeout, {
                try await client.mcpGrantList(machine: machine.innerID)
            })
            guard let grant = grantList.grants.first(where: { $0.grantID == grantID }) else {
                return nil
            }
            if grant.revoked {
                return LoadedGrant(grant: grant)
            }
            let listed = try await Self.withTimeout(timeout, {
                try await client.agentList()
            })
            let agents = McpConnectModel.editAgents(
                from: listed, machine: machine.innerID, grantedTargets: grant.agents)
            return LoadedGrant(grant: grant, agents: agents, asleep: McpConnectModel.asleepCount(
                in: listed, machine: machine.innerID, notIn: agents))
        }

        switch outcome {
        case .found(let machine, let loaded):
            if loaded.grant.revoked {
                return McpMachineGrantEditState(
                    hostID: gm.hostID,
                    grantID: gm.grantID,
                    machineID: machine.id,
                    machineLabel: gm.machineLabel.isEmpty ? machine.label : gm.machineLabel,
                    agents: [],
                    grantedTerminalIDs: [],
                    grantedTargets: [],
                    error: "This connection was revoked on this machine.",
                    devicePub: loaded.grant.devicePub
                )
            }
            return McpMachineGrantEditState(
                hostID: gm.hostID,
                grantID: gm.grantID,
                machineID: machine.id,
                machineLabel: gm.machineLabel.isEmpty ? machine.label : gm.machineLabel,
                agents: loaded.agents,
                grantedTerminalIDs: Set(loaded.grant.agents.map(\.terminalID)),
                grantedTargets: loaded.grant.agents,
                asleep: loaded.asleep,
                devicePub: loaded.grant.devicePub
            )
        case .confirmedAbsent(let machine):
            return McpMachineGrantEditState(
                hostID: gm.hostID,
                grantID: gm.grantID,
                machineID: machine.id,
                machineLabel: gm.machineLabel.isEmpty ? machine.label : gm.machineLabel,
                agents: [],
                grantedTerminalIDs: [],
                grantedTargets: [],
                error: "This connection was revoked on this machine."
            )
        case .failed(let displayName, let reasons):
            return McpMachineGrantEditState(
                hostID: gm.hostID,
                grantID: gm.grantID,
                machineID: nil,
                machineLabel: gm.machineLabel.isEmpty ? gm.hostID : gm.machineLabel,
                agents: [],
                grantedTerminalIDs: [],
                grantedTargets: [],
                error: "Couldn't reach \(displayName) (\(reasons.joined(separator: "; ")))."
            )
        case .notSaved(let displayName):
            var state = McpMachineGrantEditState(
                hostID: gm.hostID,
                grantID: gm.grantID,
                machineID: nil,
                machineLabel: gm.machineLabel.isEmpty ? gm.hostID : gm.machineLabel,
                agents: [],
                grantedTerminalIDs: [],
                grantedTargets: [],
                error: "\(displayName) isn't saved on this device."
            )
            state.isNowhere = true
            return state
        }
    }

    /// Updates a grant's allowed agent targets in place on its owning machine (`mcp.grant.update`),
    /// preserving any `agentSession` pins on unchanged entries.
    public func updateGrantTargets(
        grantID: String,
        machineID: String,
        targets: [McpAgentTarget],
        savedMachines: [McpConnectMachine]
    ) async throws -> McpGrantInfo {
        guard let machine = machine(machineID, in: savedMachines) else {
            throw McpGatewayError.message("Saved machine not found.")
        }
        var seen: Set<McpAgentTarget> = []
        var cleanTargets: [McpAgentTarget] = []
        for target in targets {
            let tid = target.terminalID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tid.isEmpty else { continue }
            let clean = McpAgentTarget(terminalID: tid, agentSession: target.agentSession)
            if seen.insert(clean).inserted {
                cleanTargets.append(clean)
            }
        }
        let finalTargets = cleanTargets
        guard !finalTargets.isEmpty else {
            throw McpGatewayError.message("Select at least one agent, or revoke this connection instead.")
        }
        let link: McpMachineLink
        do {
            link = try await Self.withTimeout(machineTimeout, { try await machine.open() }, late: {
                if case .success(let l) = $0 { await l.close() }
            })
        } catch {
            throw McpGatewayError.message("Couldn't reach \(machine.label): \(McpConnectModel.describeError(error))")
        }
        defer { Task { await link.close() } }
        do {
            let updated = try await Self.withTimeout(machineTimeout, {
                try await link.client.mcpGrantUpdate(McpGrantUpdateParams(
                    grantID: grantID,
                    agents: finalTargets,
                    machine: machine.innerID
                ))
            })
            return updated.grant
        } catch {
            throw McpGatewayError.message("Couldn't update \(machine.label): \(McpConnectModel.describeError(error))")
        }
    }

    // MARK: - Edit which machines a connection has

    /// Loads the machines of a connection, then, where the gateway can add to it, every other
    /// machine `listAgents` shows. A machine of the connection is offered again, in its place,
    /// only when its grants were read and the connection's is not live among them.
    public func loadEditState(
        of connection: McpConnection,
        savedMachines: [McpConnectMachine]
    ) async -> [McpMachineGrantEditState] {
        guard connection.canEditMachines else {
            return await loadGrantEditState(connectionMachines: connection.machines, savedMachines: savedMachines)
        }
        async let listing = listAgents(machines: savedMachines)
        var states = await loadGrantEditState(
            connectionMachines: connection.machines, savedMachines: savedMachines)
        var listed = await listing
        guard let devicePub = connection.devicePub ?? states.lazy.compactMap(\.devicePub).first else { return states }

        // Labels are compared last, when the machines known for certain are already taken.
        var unidentified: [Int] = []
        for index in states.indices {
            let state = states[index]
            let own = listed.filter { isMachine($0, of: state) }
            if own.isEmpty, knownMachineID(of: state) == nil { unidentified.append(index) }
            listed.removeAll { own.contains($0) }
            guard state.error != nil else { continue }
            if let gone = own.first(where: { entry in
                entry.unavailable == nil && (state.isRevokedThere || entry.grants.map { grants in
                    !grants.contains { $0.grantID == state.grantID && !$0.revoked }
                } == true)
            }) {
                states[index] = McpMachineGrantEditState(offering: gone, devicePub: devicePub)
            }
        }
        for index in unidentified {
            let state = states[index]
            let alike = listed.filter { entry in
                entry.machineLabel == state.machineLabel
                    && !hostMachineCache.contains { $0.value == entry.machineID && $0.key != state.hostID }
            }
            // The likeliest to be this row's machine are those that could not be asked at all,
            // then one whose grants were not read.
            let unavailable = alike.filter { $0.unavailable != nil }
            let own = unavailable.isEmpty ? Array(alike.filter { $0.grants == nil }.prefix(1)) : unavailable
            if !own.isEmpty {
                listed.removeAll { own.contains($0) }
            } else if state.isNowhere, alike.count == 1 {
                states[index] = McpMachineGrantEditState(offering: alike[0], devicePub: devicePub)
                listed.removeAll { $0 == alike[0] }
            }
        }
        return states + listed.map { McpMachineGrantEditState(offering: $0, devicePub: devicePub) }
    }

    private func knownMachineID(of state: McpMachineGrantEditState) -> String? {
        state.machineID ?? hostMachineCache[state.hostID]
    }

    /// Whether `entry` is certainly the machine of `state`: by its ID, install ID or grant.
    private func isMachine(_ entry: McpConnectMachineAgents, of state: McpMachineGrantEditState) -> Bool {
        if entry.grants?.contains(where: { $0.grantID == state.grantID }) == true { return true }
        guard let id = knownMachineID(of: state) else { return false }
        if id == entry.machineID { return true }
        guard let origin = knownOrigins[id] else { return false }
        return origin == knownOrigins[entry.machineID]
    }

    /// Saves the edit sheet: adds the newly ticked machines (grants, then the gateway), then
    /// changes the grants of the others, then removes the machines left without agents (grant,
    /// then gateway). Stops at the first failure; what was done until then is in the returned
    /// states, so that saving again continues from there.
    public func saveEdits(
        of connection: McpConnection,
        states: [McpMachineGrantEditState],
        selections: [String: Set<String>],
        savedMachines: [McpConnectMachine],
        session: AccountSession
    ) async -> (states: [McpMachineGrantEditState], error: Error?) {
        while let sweep { await sweep.value }
        savingEdits = true
        defer { savingEdits = false }
        var states = states
        do {
            guard McpConnectModel.canSaveEdits(
                states, selections: selections, canEditMachines: connection.canEditMachines
            ) else {
                throw McpGatewayError.message("Select at least one agent, or revoke this connection instead.")
            }
            states = try await addMachines(
                to: connection, states: states, selections: selections, savedMachines: savedMachines, session: session)

            let emptied = Set(connection.canEditMachines ? states.filter {
                $0.isEditable && !$0.isOffer && !$0.grantedTerminalIDs.isEmpty && selections[$0.id]?.isEmpty != false
            }.map(\.id) : [])
            for index in states.indices where !states[index].isOffer && !emptied.contains(states[index].id) {
                let saved = await McpConnectModel.saveGrantEdits(
                    states: [states[index]], selections: selections
                ) { grantID, machineID, targets in
                    try await self.updateGrantTargets(
                        grantID: grantID, machineID: machineID, targets: targets, savedMachines: savedMachines)
                }
                states[index] = saved.states[0]
                if let error = saved.error { throw error }
            }
            for state in states where emptied.contains(state.id) {
                let machine = McpConnectionMachine(
                    hostID: state.hostID, machineLabel: state.machineLabel, grantID: state.grantID, agentCount: 0)
                if let problem = await revokeGrantOnMachines(machine, saved: savedMachines) {
                    throw McpGatewayError.message("Couldn't revoke access on \(problem).")
                }
                try await gateway.removeMachine(cid: connection.cid, grantID: state.grantID, session: session)
                states.removeAll { $0.id == state.id }
            }
            return (states, nil)
        } catch {
            return (states, error)
        }
    }

    /// Creates a grant on every offered machine with ticked agents, then gives them to the
    /// gateway at once. When either fails, every grant made here is revoked.
    private func addMachines(
        to connection: McpConnection,
        states: [McpMachineGrantEditState],
        selections: [String: Set<String>],
        savedMachines: [McpConnectMachine],
        session: AccountSession
    ) async throws -> [McpMachineGrantEditState] {
        struct Added {
            let index: Int
            let record: McpPendingAdd
            let grant: CreatedGrant
            let payload: McpApproveMachinePayload
            let targets: [McpAgentTarget]
        }
        let ticked = states.indices.filter { states[$0].isOffer && selections[states[$0].id]?.isEmpty == false }
        guard !ticked.isEmpty else { return states }
        let account = try await session.requireAccountID()
        var added: [Added] = []
        do {
            for index in ticked {
                let state = states[index]
                guard let machineID = state.machineID, let devicePub = state.devicePub,
                      let machine = machine(machineID, in: savedMachines) else {
                    throw GrantProblem(message: "\(state.machineLabel) isn't saved on this device.")
                }
                let targets = McpConnectModel.selectedGrantTargets(
                    existing: [], agents: state.agents, selected: selections[state.id] ?? [])
                let record = McpPendingAdd(
                    account: account, cid: connection.cid, devicePub: devicePub, machineID: machineID)
                let known = try pendingAdds.loadPendingAdds()
                if !known.contains(record) { try pendingAdds.savePendingAdds(known + [record]) }
                let grant: McpGrantCreated
                do {
                    grant = try await Self.createGrant(
                        on: machine, label: connection.label, devicePub: devicePub, targets: targets,
                        timeout: machineTimeout)
                } catch let problem as GrantProblem {
                    // An older record may still point to a grant there.
                    if problem.cleanup == nil, !known.contains(record) { forget(record) }
                    throw problem
                }
                rememberHostMachine(hostID: grant.hostID, machineID: machineID)
                added.append(Added(
                    index: index, record: record, grant: CreatedGrant(machine: machine, grantID: grant.grantID),
                    payload: McpApproveMachinePayload(
                        grant: grant, machineLabel: state.machineLabel, targetCount: targets.count,
                        replacesGrantID: connection.machines.first { $0.hostID == grant.hostID }?.grantID),
                    targets: grant.agents.isEmpty ? targets : grant.agents))
            }
            try await gateway.addMachines(cid: connection.cid, machines: added.map(\.payload), session: session)
        } catch {
            var failures: [String] = []
            for item in added {
                if let failure = await Self.rollbackOne(item.grant, timeout: machineTimeout) {
                    failures.append(failure)
                } else {
                    forget(item.record)
                }
            }
            let problem = error as? GrantProblem
            throw Self.wrapRollback(
                problem?.message ?? McpConnectModel.describeError(error),
                rollback: problem?.cleanup,
                failures.isEmpty ? nil : "cleanup failed: \(failures.joined(separator: "; "))")
        }
        var updated = states
        for item in added {
            forget(item.record)
            updated[item.index] = states[item.index].applyingCreatedGrant(
                hostID: item.payload.hostID, grantID: item.payload.grantID, targets: item.targets)
        }
        return updated
    }

    /// A record that could not be deleted does no harm: the sweep finds nothing to revoke.
    private func forget(_ record: McpPendingAdd) {
        guard let known = try? pendingAdds.loadPendingAdds() else { return }
        try? pendingAdds.savePendingAdds(known.filter { $0 != record })
    }

    /// Lists the account's connections, and in the background takes back the grants that
    /// broken adds left on machines.
    public func listConnections(
        savedMachines: @escaping @Sendable () async -> [McpConnectMachine],
        session: AccountSession
    ) async throws -> [McpConnection] {
        let connections = try await gateway.listConnections(session: session)
        if !savingEdits, sweep == nil, (try? pendingAdds.loadPendingAdds())?.isEmpty == false {
            sweep = Task {
                await revokeLeftovers(savedMachines: savedMachines, session: session)
                sweep = nil
            }
        }
        return connections
    }

    private func revokeLeftovers(
        savedMachines: @Sendable () async -> [McpConnectMachine],
        session: AccountSession
    ) async {
        // The list is asked for again: a save may have ended since the one just shown.
        guard let account = try? await session.requireAccountID(),
              let records = try? pendingAdds.loadPendingAdds().filter({ $0.account == account }), !records.isEmpty,
              let connections = try? await gateway.listConnections(session: session) else { return }
        let saved = await savedMachines()
        for record in records {
            guard let machine = machine(record.machineID, in: saved) else { continue }
            let listed = Set(connections.first { $0.cid == record.cid }?.machines.map(\.grantID) ?? [])
            let (_, problem) = await Self.revokeGrants(
                on: machine, devicePub: record.devicePub, exceptListed: listed, timeout: machineTimeout)
            if problem == nil { forget(record) }
        }
    }
}
