import Combine
import Foundation
import HerdrKit
import Observation
import SwiftUI

/// Lazily loaded map from exact AI app connection label to client name (only when unique),
/// observed only by chat rows that render an MCP guest message for the owner.
@MainActor @Observable
final class GuestAppNameCache {
    private(set) var clientNamesByLabel: [String: String] = [:]

    func apply(_ next: [String: String]) {
        if next != clientNamesByLabel {
            clientNamesByLabel = next
        }
    }

    func clear() {
        if !clientNamesByLabel.isEmpty {
            clientNamesByLabel = [:]
        }
    }
}

/// One queued `herdrup://mcp-connect` request (either a validated link or a parse failure),
/// Identifiable so a second deep link replaces the currently presented sheet.
struct PendingMcpConnect: Identifiable, Equatable {
    enum Source: Equatable {
        case link(McpConnectLink)
        case invalidLink(String)
    }

    let id = UUID()
    let source: Source
}

/// Routes `herdrup://mcp-connect?gateway=...&request=...` deep links from cold start, warm
/// launch, signed-out state, or unlock into the approval sheet, and holds the shared
/// `McpConnectCoordinator` + connection-change broadcast for Settings › AI apps.
@MainActor
final class McpConnectRouter: ObservableObject {
    static let shared = McpConnectRouter()

    @Published var pending: PendingMcpConnect?
    /// Incremented after an approval so Settings › AI apps reloads immediately.
    @Published private(set) var connectionsVersion = 0
    /// Lazily populated label → unique client name map for guest MCP messages in Chat.
    let guestAppNames = GuestAppNameCache()

    let coordinator: McpConnectCoordinator
    private var busyPendingID: UUID?
    private var queuedPending: PendingMcpConnect?
    private var guestAppNamesLoadedVersion: Int?
    private var guestAppNamesTask: Task<Void, Never>?

    /// Share links on this device's account and saved machines.
    private lazy var liveShares = ShareLinks(
        coordinator: coordinator, session: HerdrUpAccount.shared.session,
        store: (try? FileShareRecordStore.standard()) ?? InMemoryShareRecordStore(),
        machines: { await McpConnectMachines.current() })

    #if DEBUG
    var mockAPI: McpConnectMockAPI?
    private var mockShares: ShareLinkMock?
    #endif

    /// Makes, lists and ends share links.
    var shares: any ShareBackend {
        #if DEBUG
        if let mockShares { return mockShares }
        #endif
        return liveShares
    }

    /// Whether a new share link may work in AI apps: the rest is known only once it is made.
    var sharesWithAIApps: Bool {
        #if DEBUG
        if let mockShares { return mockShares.offered }
        #endif
        return HerdrUpAccount.shared.signedIn
    }

    var isPresentingSheet: Bool { pending != nil }

    private init() {
        #if DEBUG
        if ScreenshotMock.mode != nil {
            let mock = McpConnectMockAPI.fromEnvironment()
            self.mockAPI = mock
            self.mockShares = ShareLinkMock.fromEnvironment()
        }
        #endif
        self.coordinator = McpConnectCoordinator(
            pendingAdds: (try? FileMcpPendingAddStore.standard()) ?? InMemoryMcpPendingAddStore())
    }

    /// True for any `herdrup://mcp-connect` URL (including Windows-style `herdrup://mcp-connect/?...`).
    nonisolated static func isConnectLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "herdrup",
              let host = url.host?.lowercased(), host == "mcp-connect"
        else { return false }
        return true
    }

    /// Parses and queues an incoming `herdrup://mcp-connect` URL.
    func open(_ url: URL) {
        open(url.absoluteString)
    }

    /// Parses and queues an incoming `herdrup://mcp-connect` string.
    /// If an approval is currently running, keeps the active sheet and holds one waiting
    /// request (newest wins) to present once the running sheet finishes.
    func open(_ text: String) {
        let next: PendingMcpConnect
        switch McpConnectModel.parseLink(text) {
        case .notMcpLink:
            return
        case .valid(let link):
            next = PendingMcpConnect(source: .link(link))
        case .invalid(let message):
            next = PendingMcpConnect(source: .invalidLink(message))
        }
        if let busyPendingID, pending?.id == busyPendingID {
            queuedPending = next
        } else {
            queuedPending = nil
            pending = next
        }
    }

    func setBusy(_ busy: Bool, id: UUID) {
        if busy {
            if pending?.id == id {
                busyPendingID = id
            }
        } else if busyPendingID == id {
            busyPendingID = nil
        }
    }

    func dismiss(id: UUID) {
        if busyPendingID == id {
            busyPendingID = nil
        }
        if pending?.id == id {
            pending = nil
        }
    }

    /// Presents any request that arrived while an approval was running, once the previous
    /// sheet has finished dismissing.
    func presentQueuedIfNeeded() {
        guard pending == nil, busyPendingID == nil, let next = queuedPending else { return }
        queuedPending = nil
        pending = next
    }

    func notifyApproved() {
        connectionsVersion &+= 1
    }

    /// Reads the names again after the Shared list was, but only once a chat has asked for them.
    func sharedListRefreshed() {
        guard guestAppNamesLoadedVersion != nil else { return }
        guestAppNamesLoadedVersion = nil
        ensureGuestAppNamesLoaded()
    }

    /// Reads the connections themselves, not `shares`: that list needs share links on the
    /// gateway, names people by this device's records and ends what expired links left behind.
    private func loadGuestAppNames() async throws -> [String: String] {
        #if DEBUG
        if let mockShares {
            return GuestPromptPresentation.clientNamesByLabel(
                from: try await mockShares.list().map { (label: $0.name, clientName: $0.clientName) })
        }
        #endif
        let session = HerdrUpAccount.shared.session
        guard try await session.isSignedIn() else { return [:] }
        return GuestPromptPresentation.clientNamesByLabel(
            from: try await coordinator.gateway.listConnections(session: session))
    }

    /// Lazily loads the connection list at most once per app run plus after `connectionsVersion`
    /// changes. Never blocks drawing; failures stay silent so callers show `"via AI app"`.
    func ensureGuestAppNamesLoaded() {
        let targetVersion = connectionsVersion
        guard guestAppNamesLoadedVersion != targetVersion, guestAppNamesTask == nil else { return }
        guestAppNamesTask = Task { [weak self] in
            defer { self?.guestAppNamesTask = nil }
            let names = try? await self?.loadGuestAppNames()
            guard !Task.isCancelled, let self, self.connectionsVersion == targetVersion else { return }
            if let names { self.guestAppNames.apply(names) }
            self.guestAppNamesLoadedVersion = targetVersion
        }
    }

    /// Drops any pending approval sheet and clears cached host-to-machine mappings on sign-out.
    func clearAfterSignOut() async {
        pending = nil
        busyPendingID = nil
        queuedPending = nil
        connectionsVersion = 0
        guestAppNamesTask?.cancel()
        guestAppNamesTask = nil
        guestAppNamesLoadedVersion = nil
        guestAppNames.clear()
        await coordinator.clearCache()
    }

    #if DEBUG
    /// Opens the mock approval sheet when `HERDR_MOCK_MCP_CONNECT` is set in UI tests.
    func launchMockIfConfigured() {
        guard ScreenshotMock.mode != nil,
              let mode = UITestConfig.environment["HERDR_MOCK_MCP_CONNECT"],
              !mode.isEmpty,
              pending == nil
        else { return }
        if mockAPI == nil {
            mockAPI = McpConnectMockAPI.fromEnvironment()
        }
        pending = PendingMcpConnect(source: .link(McpConnectLink(
            gateway: McpConnectModel.gatewayOrigin,
            requestID: "req-mock-1"
        )))
    }

    func resetForUITest() {
        pending = nil
        busyPendingID = nil
        queuedPending = nil
        connectionsVersion = 0
        guestAppNamesTask?.cancel()
        guestAppNamesTask = nil
        guestAppNamesLoadedVersion = nil
        guestAppNames.clear()
        mockAPI = ScreenshotMock.mode != nil ? McpConnectMockAPI.fromEnvironment() : nil
        mockShares = ScreenshotMock.mode != nil ? ShareLinkMock.fromEnvironment() : nil
        Task { await coordinator.clearCache() }
    }
    #endif
}

/// Saved owner machines on this device (never guest shares, matching desktop).
/// Machines without usable credentials on this device are passed through as unreachable so
/// fail-closed revoke/edit can name them instead of silently dropping them.
@MainActor
enum McpConnectMachines {
    /// The saved machine the app is connected to (`connectionMachineKey`), as `current` names
    /// it; nil when it is not saved.
    static func savedID(connectionKey: String) -> String? {
        let store = SavedHostsStore.shared
        return store.hosts.first { saved in
            guard case .ready(let credentials) = store.connection(for: saved) else { return false }
            return SessionChoice.machineKey(credentials) == connectionKey
        }?.id.uuidString
    }
    static func current() -> [McpConnectMachine] {
        let store = SavedHostsStore.shared
        return store.hosts.map { saved in
            switch store.connection(for: saved) {
            case .ready(let credentials):
                return McpConnectMachine(id: saved.id.uuidString, label: saved.label,
                                         originMachineID: AskPushAnswer.machineID(for: credentials)) {
                    var creds = credentials
                    creds.session = nil
                    let transport = CitadelTransport(credentials: creds, hostKeyPolicy: KeychainHostKeyPolicy.shared)
                    return McpMachineLink(client: HerdrClient(transport: transport), close: { await transport.close() })
                }
            case .missingSecret:
                return McpConnectMachine(id: saved.id.uuidString, label: saved.label) {
                    throw McpGatewayError.message("needs its key or password on this device")
                }
            case .unparseableHost:
                return McpConnectMachine(id: saved.id.uuidString, label: saved.label) {
                    throw McpGatewayError.message("saved address is invalid")
                }
            }
        }
    }
}

/// Live or mocked backend used by `McpConnectSheet` and `McpSettingsView`.
protocol McpConnectBackend: Sendable {
    func getRequest(gateway: String, requestID: String) async throws -> McpConnectRequest
    func listAgents() async -> [McpConnectMachineAgents]
    func approve(
        gateway: String,
        requestID: String,
        code: String,
        label: String,
        devicePub: String,
        selections: [McpConnectSelection]
    ) async throws -> McpConnectApproveResult
    func deny(gateway: String, requestID: String) async throws
    func listConnections() async throws -> [McpConnection]
    func renameConnection(cid: String, label: String) async throws
    func revokeConnection(cid: String, machines: [McpConnectionMachine]) async throws
    func loadEditState(of connection: McpConnection) async -> [McpMachineGrantEditState]
    func saveEdits(
        of connection: McpConnection,
        states: [McpMachineGrantEditState],
        selections: [String: Set<String>]
    ) async -> (states: [McpMachineGrantEditState], error: Error?)
}

/// Production backend talking to `McpConnectCoordinator` + `SavedHostsStore` + `HerdrUpAccount`.
struct LiveMcpConnectBackend: McpConnectBackend {
    let coordinator: McpConnectCoordinator
    let session: AccountSession

    func getRequest(gateway: String, requestID: String) async throws -> McpConnectRequest {
        try await coordinator.gateway.getRequest(gateway: gateway, requestID: requestID, session: session)
    }

    func listAgents() async -> [McpConnectMachineAgents] {
        let machines = await McpConnectMachines.current()
        return await coordinator.listAgents(machines: machines)
    }

    func approve(
        gateway: String,
        requestID: String,
        code: String,
        label: String,
        devicePub: String,
        selections: [McpConnectSelection]
    ) async throws -> McpConnectApproveResult {
        let machines = await McpConnectMachines.current()
        return try await coordinator.approve(
            gateway: gateway,
            requestID: requestID,
            code: code,
            label: label,
            devicePub: devicePub,
            selections: selections,
            machines: machines,
            session: session
        )
    }

    func deny(gateway: String, requestID: String) async throws {
        try await coordinator.gateway.denyRequest(gateway: gateway, requestID: requestID, session: session)
    }

    func listConnections() async throws -> [McpConnection] {
        try await coordinator.listConnections(
            savedMachines: { await McpConnectMachines.current() }, session: session)
    }

    func renameConnection(cid: String, label: String) async throws {
        try await coordinator.gateway.renameConnection(cid: cid, label: label, session: session)
    }

    func revokeConnection(cid: String, machines: [McpConnectionMachine]) async throws {
        let saved = await McpConnectMachines.current()
        try await coordinator.revokeConnection(
            cid: cid,
            connectionMachines: machines,
            savedMachines: saved,
            session: session
        )
    }

    func loadEditState(of connection: McpConnection) async -> [McpMachineGrantEditState] {
        let saved = await McpConnectMachines.current()
        return await coordinator.loadEditState(of: connection, savedMachines: saved)
    }

    func saveEdits(
        of connection: McpConnection,
        states: [McpMachineGrantEditState],
        selections: [String: Set<String>]
    ) async -> (states: [McpMachineGrantEditState], error: Error?) {
        let saved = await McpConnectMachines.current()
        return await coordinator.saveEdits(
            of: connection, states: states, selections: selections, savedMachines: saved, session: session)
    }
}

#if DEBUG
/// Deterministic mock backend for UI tests (`HERDR_MOCK_MCP_CONNECT=100`, etc.).
final class McpConnectMockAPI: McpConnectBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let agentCount: Int
    private let expectedCode: String
    private var attemptsLeft = 5
    private var approvedRecords: [(label: String, selections: [McpConnectSelection])] = []
    private var connections: [McpConnection]
    /// Shared terminal IDs by grant.
    private var granted: [String: Set<String>] = ["grant-1": ["term-1", "term-2"]]

    init(agentCount: Int, expectedCode: String = "ABCD2345") {
        self.agentCount = agentCount
        self.expectedCode = expectedCode
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        self.connections = [
            McpConnection(
                cid: "cid-mock-1",
                label: "Claude",
                clientName: "Claude",
                machines: [
                    McpConnectionMachine(hostID: "host-m1", machineLabel: "Work Mac", grantID: "grant-1", agentCount: 2)
                ],
                createdMs: nowMs - 86_400_000,
                lastUsedMs: nowMs - 300_000,
                canEditMachines: true,
                devicePub: Self.devicePub
            )
        ]
    }

    private static let devicePub = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    static func fromEnvironment() -> McpConnectMockAPI? {
        guard let raw = UITestConfig.environment["HERDR_MOCK_MCP_CONNECT"], !raw.isEmpty else {
            return nil
        }
        let count = Int(raw) ?? 4
        return McpConnectMockAPI(agentCount: max(0, count))
    }

    func getRequest(gateway: String, requestID: String) async throws -> McpConnectRequest {
        McpConnectRequest(
            gateway: gateway,
            requestID: requestID,
            clientName: "Claude",
            redirectHost: "claude.ai",
            devicePub: Self.devicePub,
            expiresMs: Int64(Date().timeIntervalSince1970 * 1000) + 600_000
        )
    }

    func listAgents() async -> [McpConnectMachineAgents] {
        guard agentCount > 0 else { return [] }
        let firstHalf = max(1, agentCount / 2)
        let secondHalf = agentCount - firstHalf
        let m1Agents = (1...firstHalf).map { idx in
            McpConnectAgent(
                terminalID: "term-\(idx)",
                name: "Agent \(idx)",
                title: "Workspace \(idx)",
                agent: idx % 2 == 0 ? "omp" : "claude"
            )
        }
        var result = [
            McpConnectMachineAgents(machineID: "m1", machineLabel: "Work Mac", agents: m1Agents),
            McpConnectMachineAgents(
                machineID: McpMachineID.encode(hub: "m1", inner: "garden-pi"),
                machineLabel: "Garden Pi",
                agents: [McpConnectAgent(terminalID: "term-1", name: "Sprinkler", title: "Watering plan", agent: "omp")],
                asleep: 2
            ),
        ]
        if secondHalf > 0 {
            let m2Agents = ((firstHalf + 1)...agentCount).map { idx in
                McpConnectAgent(
                    terminalID: "term-\(idx)",
                    name: "Agent \(idx)",
                    title: "Build node \(idx)",
                    agent: "codex"
                )
            }
            result.append(McpConnectMachineAgents(machineID: "m2", machineLabel: "Linux Box", agents: m2Agents))
        }
        return result
    }

    func approve(
        gateway: String,
        requestID: String,
        code: String,
        label: String,
        devicePub: String,
        selections: [McpConnectSelection]
    ) async throws -> McpConnectApproveResult {
        lock.lock(); defer { lock.unlock() }
        if McpConnectModel.normalizeHumanCode(code) != expectedCode {
            attemptsLeft = max(0, attemptsLeft - 1)
            return McpConnectApproveResult(
                approved: false,
                wrongCode: true,
                attemptsLeft: attemptsLeft,
                denied: attemptsLeft <= 0
            )
        }
        approvedRecords.append((label: label, selections: selections))
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let connMachines = selections.map { sel in
            let grantID = "grant-\(sel.machineID)-\(approvedRecords.count)"
            granted[grantID] = Set(sel.agents)
            return McpConnectionMachine(
                hostID: "host-\(sel.machineID)",
                machineLabel: Self.label(of: sel.machineID),
                grantID: grantID,
                agentCount: sel.agents.count
            )
        }
        connections.insert(McpConnection(
            cid: "cid-approved-\(approvedRecords.count)",
            label: label,
            clientName: "Claude",
            machines: connMachines,
            createdMs: nowMs,
            lastUsedMs: nowMs,
            canEditMachines: true,
            devicePub: devicePub
        ), at: 0)
        return McpConnectApproveResult(approved: true)
    }

    func deny(gateway: String, requestID: String) async throws {}

    func listConnections() async throws -> [McpConnection] {
        lock.lock(); defer { lock.unlock() }
        return connections
    }

    func renameConnection(cid: String, label: String) async throws {
        lock.withLock { replaceConnection(cid, label: label) }
    }

    /// Call with the lock held.
    private func replaceConnection(_ cid: String, label: String? = nil, machines: [McpConnectionMachine]? = nil) {
        connections = connections.map { conn in
            guard conn.cid == cid else { return conn }
            return McpConnection(
                cid: conn.cid, label: label ?? conn.label, clientName: conn.clientName,
                machines: machines ?? conn.machines, createdMs: conn.createdMs,
                lastUsedMs: conn.lastUsedMs, endedMs: conn.endedMs, endReason: conn.endReason,
                canEditMachines: conn.canEditMachines, devicePub: conn.devicePub
            )
        }
    }

    func revokeConnection(cid: String, machines: [McpConnectionMachine]) async throws {
        lock.lock(); defer { lock.unlock() }
        connections.removeAll { $0.cid == cid }
    }

    func loadEditState(of connection: McpConnection) async -> [McpMachineGrantEditState] {
        let all = await listAgents()
        let granted = lock.withLock { self.granted }
        let own = connection.machines.compactMap { gm -> McpMachineGrantEditState? in
            guard let entry = all.first(where: { "host-\($0.machineID)" == gm.hostID }) else { return nil }
            return McpMachineGrantEditState(
                hostID: gm.hostID,
                grantID: gm.grantID,
                machineID: entry.machineID,
                machineLabel: gm.machineLabel,
                agents: entry.agents,
                grantedTerminalIDs: (granted[gm.grantID] ?? []).intersection(entry.agents.map(\.terminalID)),
                asleep: entry.asleep
            )
        }
        return own + all.filter { entry in !own.contains { $0.machineID == entry.machineID } }
            .map { McpMachineGrantEditState(offering: $0, devicePub: Self.devicePub) }
    }

    private static func label(of machineID: String) -> String {
        if McpMachineID.parse(machineID) != nil { return "Garden Pi" }
        return machineID == "m1" ? "Work Mac" : "Linux Box"
    }

    func saveEdits(
        of connection: McpConnection,
        states: [McpMachineGrantEditState],
        selections: [String: Set<String>]
    ) async -> (states: [McpMachineGrantEditState], error: Error?) {
        lock.withLock {
            let machines = states.compactMap { state -> McpConnectionMachine? in
                guard let machineID = state.machineID, let agents = selections[state.id], !agents.isEmpty else { return nil }
                let grantID = state.isOffer ? "grant-\(machineID)" : state.grantID
                granted[grantID] = agents
                return McpConnectionMachine(
                    hostID: "host-\(machineID)", machineLabel: state.machineLabel,
                    grantID: grantID, agentCount: agents.count)
            }
            replaceConnection(connection.cid, machines: machines)
        }
        return (states, nil)
    }
}
#endif
