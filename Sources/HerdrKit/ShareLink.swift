import Foundation

// One link for one person: they chat with the agent in the browser, or paste the same address
// into any AI app that takes an MCP address. Mirrors desktop `desk_share_link.go`.

/// Why a share has no AI app part, in the person's words.
public enum ShareLinkReason: Equatable, Sendable {
    case signedOut, notOffered, tooMany, oldHerdr, noAgents, unsaved, otherSession, failed
    /// `oldHerdr` naming the machine, for a share that goes through two of them.
    case updateMachine(String)

    public var text: String {
        switch self {
        case .signedOut: return "Sign in to HerdrUp in Settings to share with AI apps too."
        case .notOffered: return "Sharing with AI apps isn't available yet."
        case .tooMany:
            return "You have 20 links nobody opened yet. Cancel one in Settings under Shared to share with AI apps too."
        case .oldHerdr: return "Update herdr on this machine to share with AI apps too."
        case .updateMachine(let name): return "\(name): update herdr on it to share with AI apps."
        case .noAgents: return "No agent is running in this folder, so AI apps have nothing to use."
        case .unsaved: return "Save this machine in HerdrUp to share with AI apps too."
        case .otherSession: return "AI apps can only use agents in this machine's usual session."
        case .failed: return "The AI app part couldn't be set up. Try again later."
        }
    }
}

/// The two halves of a share's address: `https://mcp.herdrup.app/i/SECRET/mcp` from the
/// gateway and herdr's chat link, whose code replaces the last `mcp`.
public enum ShareLinkURL {
    /// How long an unused link lives: the longest herdr takes, and the gateway's own limit.
    public static let ttlSecs: UInt64 = 7 * 86_400

    private static let prefix = McpConnectModel.gatewayOrigin + "/i/"
    private static let suffix = "/mcp"

    static func isInvite(_ url: String) -> Bool {
        guard url.hasPrefix(prefix), url.hasSuffix(suffix) else { return false }
        let secret = url.dropFirst(prefix.count).dropLast(suffix.count)
        return secret.count == 43 && secret.unicodeScalars.allSatisfy(isBase64URL)
    }

    /// The code of a short chat link, in its `/i/CODE` or `/i#CODE` form; nil for the long
    /// older form, which cannot be joined.
    static func chatCode(_ webURL: String) -> String? {
        guard let parts = URLComponents(string: webURL), parts.scheme == "https",
              parts.host == "guest.herdrup.app" else { return nil }
        let code: Substring
        if let fragment = parts.fragment, !fragment.isEmpty {
            guard parts.path == "/i" else { return nil }
            code = Substring(fragment)
        } else {
            guard parts.path.hasPrefix("/i/") else { return nil }
            code = parts.path.dropFirst("/i/".count)
        }
        guard code.count == 34, code.unicodeScalars.allSatisfy(isBase64URL) else { return nil }
        return String(code)
    }

    static func join(invite: String, code: String) -> String {
        invite.dropLast("mcp".count) + code
    }

    private static func isBase64URL(_ scalar: Unicode.Scalar) -> Bool {
        ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
            || scalar == "-" || scalar == "_"
    }
}

/// What one link shares, and with whom.
public struct ShareLinkRequest: Sendable {
    public var name: String
    public var from: String
    /// The agent's or folder's name for the person.
    public var what: String
    /// The saved machine this app is connected to; nil when it is not saved.
    public var machineID: String?
    /// The machine behind it that the agent runs on, as herdr names it.
    public var innerID: String?
    /// The agent's machine for the person.
    public var machineLabel: String
    /// The board shows a named session: a saved machine's grants cover only the usual one.
    public var otherSession: Bool
    /// Terminal ids as the agent's own machine knows them, with the agents' names.
    public var terminalIDs: [String]
    public var agentNames: [String]

    public init(name: String, from: String, what: String, machineID: String?, innerID: String? = nil,
                machineLabel: String, otherSession: Bool = false, terminalIDs: [String], agentNames: [String]) {
        self.name = name
        self.from = from
        self.what = what
        self.machineID = machineID
        self.innerID = innerID
        self.machineLabel = machineLabel
        self.otherSession = otherSession
        self.terminalIDs = terminalIDs
        self.agentNames = agentNames
    }
}

/// A link that was made. `url` and `created` are secrets: they live only in the open sheet.
public struct ShareLinkMade: Equatable, Sendable {
    public let created: GuestInviteCreated
    /// The address to hand out: for the browser and AI apps, or for the browser only.
    public let url: String
    /// Why it is for the browser only; nil when AI apps can use it too.
    public let reason: ShareLinkReason?
    /// What was left behind of an AI app part that could not be finished.
    public let leftover: String?
    /// Names the AI app part, for `ShareLinks.stop`.
    public let appID: String?

    public init(created: GuestInviteCreated, url: String, reason: ShareLinkReason?, leftover: String? = nil,
                appID: String? = nil) {
        self.created = created
        self.url = url
        self.reason = reason
        self.leftover = leftover
        self.appID = appID
    }
}

/// herdr refused the chat link, so nothing was shared.
public struct ShareLinkFailure: Error {
    public let cause: Error
    /// What of the AI app part could not be taken back.
    public let leftover: String?

    public init(cause: Error, leftover: String?) {
        self.cause = cause
        self.leftover = leftover
    }
}

/// Remembers one share made on this device. The gateway does not say which connections came
/// from an invite, nor where a grant lives. Holds no secret: never the link or any part of it.
public struct ShareRecord: Codable, Equatable, Sendable {
    public struct Grant: Codable, Equatable, Sendable {
        public let hostID: String
        public let grantID: String
        /// The saved machine, or the one behind it (`McpMachineID`).
        public let machineID: String

        enum CodingKeys: String, CodingKey {
            case hostID = "host_id"
            case grantID = "grant_id"
            case machineID = "machine_id"
        }
    }

    public let id: String
    public let account: String
    public let name: String
    public let agents: [String]
    public internal(set) var guestInviteID: String?
    public let createdMs: Int64
    public internal(set) var grants: [Grant]
    /// Set when the share was given up but could not be taken back completely.
    public internal(set) var abandoned: Bool?
    /// Given up, and its grants are gone: only the gateway still has to be told.
    var isSpent: Bool { abandoned == true && grants.isEmpty }

    enum CodingKeys: String, CodingKey {
        case id, account, name, agents, grants, abandoned
        case guestInviteID = "guest_invite_id"
        case createdMs = "created_ms"
    }
}

/// Keeps the share records on this device, over sign-outs.
public protocol ShareRecordStore: Sendable {
    func loadShareRecords() throws -> [ShareRecord]
    func saveShareRecords(_ records: [ShareRecord]) throws
}

public final class InMemoryShareRecordStore: ShareRecordStore, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [ShareRecord] = []

    public init() {}

    public func loadShareRecords() throws -> [ShareRecord] { lock.withLock { records } }
    public func saveShareRecords(_ records: [ShareRecord]) throws { lock.withLock { self.records = records } }
}

/// The AI app part of one share: a link nobody opened yet (`open`), or the connection made
/// from it. The gateway keeps the invite's id for its connection.
public struct SharedLink: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let open: Bool
    /// Made on this device. Otherwise only its name says whose it is.
    public let known: Bool
    public let clientName: String
    /// As shared; the owner can change them later (`ShareLinks.agentNames`).
    public var agents: [String]
    public let machines: [McpConnectionMachine]
    public let guestInviteID: String?
    public let createdMs: Int64
    public let expiresMs: Int64?
    public let lastUsedMs: Int64
    /// Its account is not signed in here, so only this device's record says it exists and
    /// nobody knows whether it was opened. It can still be ended on its machines.
    public let recorded: Bool

    public init(id: String, name: String, open: Bool, known: Bool, clientName: String = "", agents: [String] = [],
                machines: [McpConnectionMachine] = [], guestInviteID: String? = nil, createdMs: Int64 = 0,
                expiresMs: Int64? = nil, lastUsedMs: Int64 = 0, recorded: Bool = false) {
        self.recorded = recorded
        self.id = id
        self.name = name
        self.open = open
        self.known = known
        self.clientName = clientName
        self.agents = agents
        self.machines = machines
        self.guestInviteID = guestInviteID
        self.createdMs = createdMs
        self.expiresMs = expiresMs
        self.lastUsedMs = lastUsedMs
    }

    public var appName: String { clientName.isEmpty ? "AI app" : "AI app (\(clientName))" }

    /// "llm-opt, bench on Work Mac"; "2 agents on Work Mac" when their names aren't known.
    public var detail: String {
        let count = machines.reduce(0) { $0 + $1.agentCount }
        let what = agents.isEmpty ? "\(count) agent\(count == 1 ? "" : "s")" : agents.joined(separator: ", ")
        let places = machines.map(\.machineLabel).filter { !$0.isEmpty }
        return places.isEmpty ? what : "\(what) on \(places.joined(separator: ", "))"
    }
}

/// Makes, lists and ends share links across the gateway, the machines and the records on
/// this device.
public actor ShareLinks {
    /// How old a share must be before a missing invite means it is over: a gateway draft,
    /// which its list leaves out, lives 15 minutes.
    static let settleMs: Int64 = 20 * 60 * 1000
    /// The gateway's `end_reason` of an invite nobody used, which it lists as an ended
    /// connection without a client name.
    private static let expiredInvite = "expired_unredeemed"

    private let coordinator: McpConnectCoordinator
    private let session: AccountSession
    private let store: any ShareRecordStore
    private let machines: @Sendable () async -> [McpConnectMachine]
    private let now: @Sendable () -> Date
    /// One clean-up runs at a time, behind the list that found something to clean.
    private(set) var cleaning: Task<Void, Never>?

    public init(coordinator: McpConnectCoordinator, session: AccountSession, store: any ShareRecordStore,
                machines: @escaping @Sendable () async -> [McpConnectMachine],
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.coordinator = coordinator
        self.session = session
        self.store = store
        self.machines = machines
        self.now = now
    }

    private var nowMs: Int64 { Int64(now().timeIntervalSince1970 * 1000) }

    // MARK: - Create

    private enum AppPart {
        case made(ShareRecord, url: String)
        case left(ShareLinkReason, leftover: String?)
    }

    /// Makes the AI app part, then the chat link with `chat`, and joins them. Without the
    /// first the chat link is still made; without the second the first is taken back.
    public func create(_ request: ShareLinkRequest,
                       chat: @Sendable () async throws -> GuestInviteCreated) async throws -> ShareLinkMade {
        let app = await makeAppPart(request)
        let created: GuestInviteCreated
        do {
            created = try await chat()
        } catch {
            switch app {
            case .made(let record, _):
                throw ShareLinkFailure(cause: error, leftover: await undo(record, label: request.machineLabel))
            case .left(_, let leftover):
                throw ShareLinkFailure(cause: error, leftover: leftover)
            }
        }
        switch app {
        case .left(let reason, let leftover):
            return ShareLinkMade(created: created, url: created.shareableWebURL, reason: reason, leftover: leftover)
        case .made(var record, let url):
            record.guestInviteID = created.invite.inviteID
            let reason: ShareLinkReason
            if let code = ShareLinkURL.chatCode(created.webURL) {
                do {
                    try put(record)
                    return ShareLinkMade(created: created, url: ShareLinkURL.join(invite: url, code: code),
                                         reason: nil, appID: record.id)
                } catch {
                    reason = .failed
                }
            } else {
                // A herdr that makes only the long chat link.
                reason = request.innerID == nil ? .oldHerdr : .updateMachine(request.machineLabel)
            }
            let leftover = await undo(record, label: request.machineLabel)
            return ShareLinkMade(created: created, url: created.shareableWebURL, reason: reason, leftover: leftover)
        }
    }

    /// Takes back a whole link nobody got to see: the AI app part, then the chat link with
    /// `cancelChat`. Returns what could not be taken back.
    public func discard(_ made: ShareLinkMade,
                        cancelChat: @Sendable (_ inviteID: String) async throws -> Void) async -> [String] {
        var problems: [String] = []
        if let id = made.appID {
            do { try await stop(id: id, machines: []) } catch {
                problems.append("Couldn't stop the AI app part: \(McpConnectModel.describeError(error))")
            }
        }
        do { try await cancelChat(made.created.invite.inviteID) } catch {
            problems.append("Couldn't stop the chat link: \(McpConnectModel.describeError(error))")
        }
        return problems
    }

    /// A gateway invite, a grant for its key, then the invite finished with that grant.
    /// Unless `.made`, nothing usable is left.
    private func makeAppPart(_ request: ShareLinkRequest) async -> AppPart {
        let name = Self.label(request.name), from = Self.label(request.from)
        // herdr refuses the chat link in its own words.
        guard !name.isEmpty, !from.isEmpty else { return .left(.failed, leftover: nil) }
        guard !request.terminalIDs.isEmpty else { return .left(.noAgents, leftover: nil) }
        guard let machineID = request.machineID,
              let machine = await machines().first(where: { $0.id == machineID }) else {
            return .left(.unsaved, leftover: nil)
        }
        guard !request.otherSession else { return .left(.otherSession, leftover: nil) }

        let account: String
        let draft: McpInviteDraft
        do {
            guard try await session.isSignedIn() else { return .left(.signedOut, leftover: nil) }
            account = try await session.requireAccountID()
            draft = try await coordinator.gateway.createInvite(session: session)
        } catch McpGatewayError.notFound {
            return .left(.notOffered, leftover: nil)
        } catch McpGatewayError.conflict {
            return .left(.tooMany, leftover: nil)
        } catch {
            return .left(Self.reason(error), leftover: nil)
        }
        var record = ShareRecord(id: draft.inviteID, account: account, name: name, agents: request.agentNames,
                                 guestInviteID: nil, createdMs: nowMs, grants: [], abandoned: nil)

        let targets = request.terminalIDs.map { McpAgentTarget(terminalID: $0) }
        let grant: McpGrantCreated
        switch await coordinator.createShareGrant(on: machine, innerID: request.innerID, label: request.machineLabel,
                                                  person: name, devicePub: draft.devicePub, targets: targets) {
        case .created(let created):
            grant = created
        case .unsupported:
            _ = await undo(record, label: request.machineLabel)
            return .left(request.innerID == nil ? .oldHerdr : .updateMachine(machine.label), leftover: nil)
        case .unreachable:
            _ = await undo(record, label: request.machineLabel)
            return .left(.failed, leftover: nil)
        case .failed(let error, let cleanup):
            _ = await undo(record, label: request.machineLabel)
            let old = request.innerID != nil && Self.lacksGrants(error)
            return .left(old ? .updateMachine(request.machineLabel) : .failed,
                         leftover: cleanup.map { "The AI app part couldn't be taken back: \($0)." })
        }
        record.grants = [ShareRecord.Grant(
            hostID: grant.hostID, grantID: grant.grantID,
            machineID: request.innerID.map { McpMachineID.encode(hub: machineID, inner: $0) } ?? machineID)]
        do {
            // Remembered before the link can be used, so that a share left half made is
            // cleaned up when the Shared list loads.
            try put(record)
            try await coordinator.gateway.finishInvite(
                id: draft.inviteID, label: name, from: from, what: Self.label(request.what),
                machines: [McpApproveMachinePayload(grant: grant, machineLabel: request.machineLabel,
                                                    targetCount: targets.count)],
                session: session)
        } catch {
            return .left(Self.reason(error), leftover: await undo(record, label: request.machineLabel))
        }
        return .made(record, url: draft.url)
    }

    /// Takes back the AI app part of a share whose link nobody got. What cannot be undone now
    /// stays recorded, and the next Shared list tries it again. Returns what is left.
    private func undo(_ record: ShareRecord, label: String) async -> String? {
        var problems: [String] = []
        do {
            try await coordinator.gateway.deleteInvite(id: record.id, session: session)
        } catch where !record.grants.isEmpty {
            problems.append(McpConnectModel.describeError(error))
        } catch {
            // Not finished, so it opens nothing, and the gateway drops it in minutes.
        }
        problems += await revoke(record.grants) { _ in label }
        guard !problems.isEmpty else {
            // A record that stays by mistake is dropped by the next clean-up.
            try? drop(record.id)
            return nil
        }
        var left = record
        left.abandoned = true
        let text = "The AI app part couldn't be taken back: \(problems.joined(separator: "; "))."
        do { try put(left) } catch { return text }
        return text + " HerdrUp tries again when you open Shared in Settings."
    }

    /// Revokes grants where they were made; returns why some could not be.
    private func revoke(_ grants: [ShareRecord.Grant], label: (ShareRecord.Grant) -> String) async -> [String] {
        guard !grants.isEmpty else { return [] }
        let saved = await machines()
        var failed: [String] = []
        for grant in grants {
            if let problem = await coordinator.revokeShareGrant(
                hostID: grant.hostID, grantID: grant.grantID, machineID: grant.machineID,
                label: label(grant), saved: saved) {
                failed.append(problem)
            }
        }
        return failed
    }

    private static func reason(_ error: Error) -> ShareLinkReason {
        switch error {
        case McpGatewayError.signedOut, AccountError.signedOut: return .signedOut
        default: return .failed
        }
    }

    /// Whether a machine behind another refused a grant because its herdr is too old.
    private static func lacksGrants(_ error: Error) -> Bool {
        guard let api = error as? APIError else { return false }
        return ["unsupported", "federation_protocol_mismatch"].contains(api.code)
            || HerdrClient.isUnknownMethod(api, "mcp.grant.create")
    }

    private static func label(_ raw: String) -> String {
        String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(McpConnectModel.maxLabelCount))
    }

    // MARK: - List

    /// The AI app part of every share: links nobody opened yet, live connections, and what
    /// this device shared under another account or before signing out (`recorded`). Also
    /// starts taking away what links that are over left on the machines.
    public func list() async throws -> [SharedLink] {
        guard let account = try await account() else { return try await recordedLinks(besides: nil) }
        let invites: [McpInvite]?
        let connections: [McpConnection]
        do {
            // Invites before connections: a link opened in between shows up as a connection,
            // never as missing from both.
            invites = try await coordinator.gateway.listInvites(session: session)
            connections = invites == nil ? [] : try await coordinator.gateway.listConnections(session: session)
        } catch McpGatewayError.signedOut { // ended elsewhere
            return try await recordedLinks(besides: nil)
        }
        let elsewhere = try await recordedLinks(besides: account)
        guard let invites else { return elsewhere }
        let records = try store.loadShareRecords().filter { $0.account == account }
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        await coordinator.rememberShareMachines(Dictionary(
            records.flatMap(\.grants).map { ($0.hostID, $0.machineID) }, uniquingKeysWith: { _, last in last }))

        var links: [SharedLink] = []
        var over: [(id: String, machines: [McpConnectionMachine])] = []
        var ended: [ShareRecord] = []
        var listed: Set<String> = []
        for connection in connections {
            listed.insert(connection.cid)
            if !connection.isEnded {
                let record = byID[connection.cid]
                if record?.isSpent == true { continue } // gives nothing any more
                links.append(SharedLink(
                    id: connection.cid, name: record?.name ?? connection.label, // renamed under AI apps
                    open: false, known: record != nil, clientName: connection.clientName,
                    agents: record?.agents ?? [], machines: connection.machines, guestInviteID: record?.guestInviteID,
                    createdMs: connection.createdMs, lastUsedMs: connection.lastUsedMs))
            } else if connection.endReason == Self.expiredInvite, connection.clientName.isEmpty {
                over.append((connection.cid, connection.machines))
            } else if let record = byID[connection.cid] {
                ended.append(record)
            }
        }
        for invite in invites where listed.insert(invite.inviteID).inserted {
            let record = byID[invite.inviteID]
            if record?.isSpent == true { continue }
            links.append(SharedLink(
                id: invite.inviteID, name: record?.name ?? invite.label, open: true, known: record != nil,
                agents: record?.agents ?? [], machines: invite.machines, guestInviteID: record?.guestInviteID,
                createdMs: invite.createdMs, expiresMs: invite.expiresMs))
        }
        let settled = nowMs - Self.settleMs
        for record in records where record.abandoned == true
            || (!listed.contains(record.id) && record.createdMs < settled) {
            over.append((record.id, []))
        }
        if !over.isEmpty || !ended.isEmpty, cleaning == nil {
            let work = over, used = ended
            cleaning = Task {
                // The grants have no end of their own: herdr would end the connection made
                // from the link with it. A machine out of reach is tried with the next list.
                for share in work { try? await stop(id: share.id, machines: share.machines) }
                // Used and then ended at the gateway, which keeps them for their app's name.
                for record in used {
                    let left = await revoke(record.grants) { _ in "" }
                    if left.isEmpty { try? drop(record.id) }
                }
                cleaning = nil
            }
        }
        return links + elsewhere
    }

    /// The account signed in now.
    private func account() async throws -> String? {
        guard try await session.isSignedIn() else { return nil }
        do { return try await session.requireAccountID() } catch AccountError.signedOut { return nil }
    }

    /// The shares made on this device under another account than `account`. The gateway does
    /// not list them here, but their grants still give access.
    private func recordedLinks(besides account: String?) async throws -> [SharedLink] {
        let records = try store.loadShareRecords().filter { $0.account != account && $0.abandoned != true }
        guard !records.isEmpty else { return [] }
        let labels = Dictionary(await machines().map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        return records.map { record in
            SharedLink(id: record.id, name: record.name, open: false, known: true, agents: record.agents,
                       machines: record.grants.map {
                           McpConnectionMachine(hostID: $0.hostID, machineLabel: labels[$0.machineID] ?? "",
                                                grantID: $0.grantID, agentCount: record.agents.count)
                       },
                       guestInviteID: record.guestInviteID, createdMs: record.createdMs, recorded: true)
        }
    }

    /// Whether `list` could ask for what was shared on other devices.
    public func isSignedIn() async -> Bool { (try? await account()) != nil }

    /// The agents an AI app can use now, by name: the owner can change them under AI apps.
    /// Nil when a machine doesn't answer.
    public func agentNames(of link: SharedLink) async -> [String]? {
        let states = await coordinator.loadGrantEditState(connectionMachines: link.machines, savedMachines: await machines())
        guard !states.isEmpty, states.allSatisfy({ $0.error == nil }) else { return nil }
        return states.flatMap { state in
            state.agents.filter { state.grantedTerminalIDs.contains($0.terminalID) }.map(\.name)
        }
    }

    // MARK: - Stop

    /// Ends the AI app part of one share, opened or not: the link is withdrawn first so that
    /// nobody opens it meanwhile, then its grants are revoked and the connection made from it
    /// is removed. It stays listed when a machine cannot be reached, so it can be tried again.
    /// Without the share's account its grants alone are revoked: nobody can use an agent with
    /// what is left, and the gateway is told when that account is signed in again.
    public func stop(id: String, machines listed: [McpConnectionMachine]) async throws {
        let record = try store.loadShareRecords().first { $0.id == id }
        var withAccount = true
        if let record { withAccount = try await account() == record.account }
        if withAccount {
            do {
                try await coordinator.gateway.deleteInvite(id: id, session: session)
            } catch McpGatewayError.signedOut where record != nil {
                withAccount = false
            }
        }
        let grants = record?.grants ?? []
        let failed = await revoke(grants) { grant in
            listed.first { $0.grantID == grant.grantID }?.machineLabel ?? ""
        }
        guard failed.isEmpty else {
            throw McpGatewayError.message("Couldn't revoke access on \(failed.joined(separator: "; "))")
        }
        if !withAccount, var record {
            record.grants = []
            record.abandoned = true
            try put(record)
            return
        }
        try await coordinator.revokeConnection(
            cid: id, connectionMachines: listed.filter { machine in !grants.contains { $0.grantID == machine.grantID } },
            savedMachines: await machines(), session: session)
        try drop(id)
    }

    // MARK: - Records

    private func put(_ record: ShareRecord) throws {
        var all = try store.loadShareRecords()
        if let index = all.firstIndex(where: { $0.id == record.id }) {
            all[index] = record
        } else {
            all.append(record)
        }
        try store.saveShareRecords(all)
    }

    private func drop(_ id: String) throws {
        var all = try store.loadShareRecords()
        guard let index = all.firstIndex(where: { $0.id == id }) else { return }
        all.remove(at: index)
        try store.saveShareRecords(all)
    }
}

// MARK: - Who has what

/// One person's chats on one machine.
public struct SharedChat: Identifiable, Sendable {
    public let person: GuestPerson
    public let machine: GuestMachine
    /// The machine's last `guest.list` failed, so this is the person as last loaded.
    public let stale: Bool
    public var id: String { "\(machine.alias ?? "")|\(person.id)" }

    public init(person: GuestPerson, machine: GuestMachine, stale: Bool = false) {
        self.person = person
        self.machine = machine
        self.stale = stale
    }
}

/// A chat link nobody opened yet.
public struct SharedInvite: Identifiable, Sendable {
    public let invite: GuestInviteRecord
    public let machine: GuestMachine
    public var id: String { "\(machine.alias ?? "")|\(invite.inviteID)" }

    public init(invite: GuestInviteRecord, machine: GuestMachine) {
        self.invite = invite
        self.machine = machine
    }
}

/// One link that is still waiting, in the browser, in an AI app, or in both.
public struct UnopenedLink: Identifiable, Sendable {
    public let invite: SharedInvite?
    public let app: SharedLink?
    /// The other half was opened already.
    public let halfUsed: Bool
    /// The other half is a chat link on a machine that didn't answer.
    public var chatUnchecked = false

    public var id: String { invite?.id ?? "app|\(app?.id ?? "")" }
    public var expiresMs: UInt64? { invite?.invite.expiresMs ?? app?.expiresMs.map { UInt64(clamping: $0) } }
    public var createdMs: UInt64 { invite?.invite.createdMs ?? UInt64(clamping: app?.createdMs ?? 0) }
    public var state: String {
        if app?.recorded == true {
            return "Link not opened in the browser yet. Sign in to the HerdrUp account you shared it with "
                + "to see if an AI app uses it"
        }
        guard halfUsed else { return "Link not opened yet" }
        if chatUnchecked { return "Link not opened in an AI app yet. Its chat part couldn't be checked" }
        return invite == nil ? "Link not opened in an AI app yet" : "Link not opened in the browser yet"
    }
}

/// Everything shared with one person, by the name the owner gave them.
public struct Sharer: Identifiable, Sendable {
    public let name: String
    public fileprivate(set) var chats: [SharedChat] = []
    public fileprivate(set) var apps: [SharedLink] = []
    public fileprivate(set) var unopened: [UnopenedLink] = []

    public var id: String { name }
    public var hasAccess: Bool { !chats.isEmpty || !apps.isEmpty }
    /// AI apps that only have the person's name: maybe the owner's own.
    public var untiedApps: [SharedLink] { apps.filter { !$0.known } }

    /// Fills in what is known of the AI apps now, such as their agents.
    public mutating func updateApps(_ update: (SharedLink) -> SharedLink) {
        apps = apps.map(update)
    }

    public var lastUsedMs: UInt64? {
        (chats.compactMap(\.person.lastSeenMs) + apps.filter { $0.lastUsedMs > 0 }.map { UInt64($0.lastUsedMs) }).max()
    }

    /// "Chat · AI app (Claude)".
    public var ways: String {
        var ways = chats.isEmpty ? [] : ["Chat"]
        for app in apps where !ways.contains(app.appName) { ways.append(app.appName) }
        return ways.joined(separator: " · ")
    }

    /// Groups chats, chat links and AI apps by person, last used first. An AI app this device
    /// did not share is listed only with a person who has something else. `complete`: every
    /// machine answered, so a chat link that isn't listed was opened.
    public static func group(chats: [SharedChat], invites: [SharedInvite], links: [SharedLink],
                             nowMs: UInt64, complete: Bool = true) -> [Sharer] {
        var order: [String] = []
        var byName: [String: Sharer] = [:]
        func add(_ name: String, _ change: (inout Sharer) -> Void) {
            if byName[name] == nil { order.append(name) }
            change(&byName[name, default: Sharer(name: name)])
        }
        for chat in chats { add(chat.person.name) { $0.chats.append(chat) } }
        var waiting = links.filter { link in
            link.open && link.expiresMs.map { UInt64(clamping: $0) > nowMs } ?? true
        }
        // A recorded link may be unopened as well: with an unopened chat part, cancelling ends both.
        var cancelled: Set<String> = []
        for invite in invites {
            let link = links.first { $0.guestInviteID == invite.invite.inviteID }
            let app = link.flatMap { link in link.recorded ? link : waiting.first { $0.id == link.id } }
            waiting.removeAll { $0.id == app?.id }
            if let app { cancelled.insert(app.id) }
            add(invite.invite.name) {
                $0.unopened.append(UnopenedLink(invite: invite, app: app, halfUsed: link?.open == false))
            }
        }
        for link in waiting {
            add(link.name) {
                $0.unopened.append(UnopenedLink(invite: nil, app: link, halfUsed: link.guestInviteID != nil,
                                                chatUnchecked: link.guestInviteID != nil && !complete))
            }
        }
        for link in links where !link.open && link.known && !cancelled.contains(link.id) {
            add(link.name) { $0.apps.append(link) }
        }
        for link in links where !link.open && !link.known && byName[link.name] != nil {
            add(link.name) { $0.apps.append(link) }
        }
        return order.compactMap { byName[$0] }.enumerated().sorted { a, b in
            let used = (a.element.lastUsedMs ?? 0, b.element.lastUsedMs ?? 0)
            return used.0 == used.1 ? a.offset < b.offset : used.0 > used.1
        }.map(\.element)
    }
}

/// One thing to end when sharing with a person stops.
public struct ShareEnding: Sendable {
    public enum Target: Sendable {
        case app(SharedLink)
        case invite(SharedInvite)
        case chat(SharedChat)
        /// Something that couldn't be looked for, and why: it is said to be left.
        case unchecked(String)
    }

    public let target: Target
    /// "Couldn't stop <what>".
    public let what: String

    /// What couldn't be looked for, and why: the AI apps, or the chats of some machine.
    public struct Missed: Sendable {
        public let apps: String?
        public let chats: String?

        public init(apps: String? = nil, chats: String? = nil) {
            self.apps = apps
            self.chats = chats
        }
    }

    /// Both halves of a link nobody opened: the AI app part, then the chat link.
    public static func of(_ link: UnopenedLink, missed: Missed = Missed()) -> [ShareEnding] {
        let app = link.app.map { ShareEnding(target: .app($0), what: "the AI app part") }
            ?? missed.apps.map { ShareEnding(target: .unchecked($0), what: "its AI app part, if it has one") }
        let chat = link.invite.map { ShareEnding(target: .invite($0), what: "the chat link") }
            ?? (link.app?.guestInviteID == nil ? nil : missed.chats).map {
                ShareEnding(target: .unchecked($0), what: "its chat part, if it is still open")
            }
        return [app, chat].compactMap { $0 }
    }

    public static func of(_ app: SharedLink) -> ShareEnding {
        ShareEnding(target: .app(app), what: app.appName)
    }

    /// Everything of one person, links first so that nobody opens one meanwhile. An AI app
    /// that may be the owner's own only when it is in `ticked`.
    public static func all(of sharer: Sharer, ticked: Set<String> = [], missed: Missed = Missed()) -> [ShareEnding] {
        sharer.unopened.flatMap { of($0, missed: missed) }
            + sharer.apps.filter { $0.known || ticked.contains($0.id) }.map { of($0) }
            + sharer.chats.map { ShareEnding(target: .chat($0), what: "chat on \($0.machine.label)") }
    }

    /// Tries every one, whatever fails, and returns a line for each that could not be ended.
    public static func run(_ endings: [ShareEnding], describe: (Error) -> String,
                           end: (Target) async throws -> Void) async -> [String] {
        var failures: [String] = []
        for ending in endings {
            do {
                try await end(ending.target)
            } catch {
                failures.append("Couldn't stop \(ending.what): \(describe(error))")
            }
        }
        return failures
    }
}
