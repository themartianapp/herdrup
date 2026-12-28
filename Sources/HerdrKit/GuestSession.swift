import Foundation

/// What a guest holds after accepting an invite: one agent or one dynamic folder on someone
/// else's machine. The app persists this as a "shared with you" machine.
public struct GuestAccess: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let guestID: String
    /// The name the host labels this guest's prompts with.
    public let guestName: String
    public let machineLabel: String
    public let ownerName: String
    /// Agent name for a single-agent share (or the selected member name for a member-scoped view).
    public let agentName: String
    /// The host-local pane/terminal id of the shared agent (`""` on a folder-level share).
    public let agentTarget: String
    public let endpoint: RelayEndpoint
    public let acceptedAt: Date
    /// Redeemed with this account's statement (herdr binds the grant to the account), so
    /// every hello for it must carry a fresh statement. Saved shares from before default to
    /// false: plain, as they were redeemed.
    public let accountBound: Bool
    /// Present for a dynamic folder share (`jerryfane/herdr#870`); nil for a single-agent share.
    public let folderID: String?
    /// Last-known human name of the shared folder (updated live from `agent.list` / `hello`).
    public let folderName: String?
    /// True when the host reported that the shared folder was deleted.
    public let folderDeleted: Bool

    public var id: String { "\(endpoint.hostID)/\(guestID)" }

    /// Whether this grant is a dynamic folder share rather than a single-agent share.
    public var isFolder: Bool { folderID != nil }

    /// Primary label for this share: folder name (or id) for folder shares, else agent name.
    public var displayTitle: String {
        if let folderID {
            if let folderName, !folderName.isEmpty { return folderName }
            return folderID
        }
        return agentName
    }

    public init(
        guestID: String, guestName: String, machineLabel: String, ownerName: String,
        agentName: String, agentTarget: String, endpoint: RelayEndpoint, acceptedAt: Date,
        accountBound: Bool = false, folderID: String? = nil, folderName: String? = nil,
        folderDeleted: Bool = false
    ) {
        self.guestID = guestID
        self.guestName = guestName
        self.machineLabel = machineLabel
        self.ownerName = ownerName
        self.agentName = agentName
        self.agentTarget = agentTarget
        self.endpoint = endpoint
        self.acceptedAt = acceptedAt
        self.accountBound = accountBound
        self.folderID = folderID.flatMap { $0.isEmpty ? nil : $0 }
        self.folderName = folderName.flatMap { $0.isEmpty ? nil : $0 }
        self.folderDeleted = folderDeleted
    }

    private enum CodingKeys: String, CodingKey {
        case guestID, guestName, machineLabel, ownerName, agentName, agentTarget, endpoint, acceptedAt, accountBound
        case folderID, folderName, folderDeleted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            guestID: try container.decode(String.self, forKey: .guestID),
            guestName: try container.decode(String.self, forKey: .guestName),
            machineLabel: try container.decode(String.self, forKey: .machineLabel),
            ownerName: try container.decode(String.self, forKey: .ownerName),
            agentName: try container.decodeIfPresent(String.self, forKey: .agentName) ?? "",
            agentTarget: try container.decodeIfPresent(String.self, forKey: .agentTarget) ?? "",
            endpoint: try container.decode(RelayEndpoint.self, forKey: .endpoint),
            acceptedAt: try container.decode(Date.self, forKey: .acceptedAt),
            accountBound: try container.decodeIfPresent(Bool.self, forKey: .accountBound) ?? false,
            folderID: try container.decodeIfPresent(String.self, forKey: .folderID),
            folderName: try container.decodeIfPresent(String.self, forKey: .folderName),
            folderDeleted: try container.decodeIfPresent(Bool.self, forKey: .folderDeleted) ?? false)
    }

    /// The composer placeholder: "Message <agent> as <name>".
    public var composerPlaceholder: String {
        let targetName = agentName.isEmpty ? displayTitle : agentName
        return "Message \(targetName) as \(guestName)"
    }

    /// Whether `agent` is the one this share grants: listed by the grant's terminal id, or
    /// by its pane id (a guest's projection may omit `terminal_id`).
    public func isSharedAgent(_ agent: AgentInfo) -> Bool {
        agent.terminalID == agentTarget || agent.paneID == agentTarget
    }

    /// Single shared-agent matching selector: match by `terminalID` or `paneID` first; fall
    /// back to `name` ONLY when `terminalID` is absent or empty (so a same-name row from a
    /// previous terminal id never matches a rebound target).
    static func selectSharedAgent<Element>(
        target: String,
        named name: String?,
        in candidates: [Element],
        terminalID: (Element) -> String?,
        paneID: (Element) -> String?,
        name candidateName: (Element) -> String?
    ) -> Element? {
        if let byID = candidates.first(where: { terminalID($0) == target || paneID($0) == target }) {
            return byID
        }
        guard let name, !name.isEmpty else { return nil }
        return candidates.first { candidate in
            let tid = terminalID(candidate)
            return (tid == nil || tid?.isEmpty == true) && candidateName(candidate) == name
        }
    }

    /// Selects this share's agent row from `agents` using the shared precedence rule.
    public func selectSharedAgent(in agents: [AgentInfo]) -> AgentInfo? {
        Self.selectSharedAgent(
            target: agentTarget, named: agentName, in: agents,
            terminalID: \.terminalID, paneID: \.paneID, name: \.name)
    }

    /// This share under the name the host lists its agent by now, or nil when the name is
    /// unchanged or the host does not list the shared agent (`isSharedAgent`). The grant is
    /// the agent in that terminal, so it survives the owner renaming the agent.
    public func renamed(listing agents: [AgentInfo]) -> GuestAccess? {
        guard !isFolder else { return nil }
        guard let name = agents.first(where: isSharedAgent)?.name,
              !name.isEmpty, name != agentName else { return nil }
        return GuestAccess(guestID: guestID, guestName: guestName, machineLabel: machineLabel,
                           ownerName: ownerName, agentName: name, agentTarget: agentTarget,
                           endpoint: endpoint, acceptedAt: acceptedAt, accountBound: accountBound)
    }

    /// This folder share updated with live `folder` metadata from `agent.list` or `hello`,
    /// or nil when nothing changed or this is not a matching folder share.
    public func withFolder(_ folder: GuestFolderInfo) -> GuestAccess? {
        guard folderID == nil || folderID == folder.id else { return nil }
        let nextName = folder.name.isEmpty ? (folderName ?? folder.id) : folder.name
        guard folderID != folder.id || folderName != nextName || folderDeleted != folder.deleted else { return nil }
        return GuestAccess(guestID: guestID, guestName: guestName, machineLabel: machineLabel,
                           ownerName: ownerName, agentName: agentName, agentTarget: agentTarget,
                           endpoint: endpoint, acceptedAt: acceptedAt, accountBound: accountBound,
                           folderID: folder.id, folderName: nextName, folderDeleted: folder.deleted)
    }

    /// Returns a member-scoped view of this folder share targeting `member` (for opening
    /// `GuestPaneView` on one live member of a shared folder).
    public func forFolderMember(_ member: GuestFolderMember) -> GuestAccess {
        GuestAccess(guestID: guestID, guestName: guestName, machineLabel: machineLabel,
                    ownerName: ownerName, agentName: member.name, agentTarget: member.target,
                    endpoint: endpoint, acceptedAt: acceptedAt, accountBound: accountBound,
                    folderID: folderID, folderName: folderName, folderDeleted: folderDeleted)
    }

    /// This share updated with the host's hello `agent` binding (a recreated terminal's new
    /// `target`, and its current `name` if valid), or nil when neither changed or the target
    /// is invalid. Preserves every other field of the grant.
    public func rebound(to binding: GuestAgentBinding) -> GuestAccess? {
        guard !isFolder else { return nil }
        guard let nextTarget = GuestAgentBinding.validTarget(binding.target) else { return nil }
        let nextName = binding.name.flatMap(GuestAgentBinding.validName) ?? agentName
        guard nextTarget != agentTarget || nextName != agentName else { return nil }
        return GuestAccess(guestID: guestID, guestName: guestName, machineLabel: machineLabel,
                           ownerName: ownerName, agentName: nextName, agentTarget: nextTarget,
                           endpoint: endpoint, acceptedAt: acceptedAt, accountBound: accountBound)
    }

    /// This share with `binding` applied when valid and changed, else `self`.
    public func effective(with binding: GuestAgentBinding?) -> GuestAccess {
        binding.flatMap(rebound(to:)) ?? self
    }

    /// Applies `binding` to the share matching `id` in `shares`, returning the updated share
    /// when it exists and changed. Never inserts or resurrects a removed share.
    @discardableResult
    public static func applyRebind(
        _ binding: GuestAgentBinding, forID id: GuestAccess.ID, in shares: inout [GuestAccess]
    ) -> GuestAccess? {
        guard let index = shares.firstIndex(where: { $0.id == id }),
              let updated = shares[index].rebound(to: binding) else { return nil }
        shares[index] = updated
        return updated
    }

    /// The name to address the shared agent by (a guest's `gram.post` `to`): the one the
    /// host lists it under now (only when the listed agent matches this share's current
    /// target, never a stale row from a pre-rebind terminal), since the saved name can lag
    /// a rename between home polls; else the saved/rebound one.
    public func liveAgentName(listed agent: AgentInfo?) -> String {
        guard let agent, isSharedAgent(agent), let name = agent.name, !name.isEmpty else { return self.agentName }
        return name
    }

    /// Where a guest pane's Gram posts (its attachments) go. A folder member view posts to its
    /// member's terminal, its identity: the host resolves a name against the roster at post
    /// time, and the owner can give the name to another terminal while an upload runs; a
    /// terminal no longer in the folder is refused, leaving the draft and files. A single-agent
    /// share posts to the name its host lists the agent by now (the guest posting contract).
    public func gramPostRecipient(listed agent: AgentInfo?) -> String {
        isFolder ? agentTarget : liveAgentName(listed: agent)
    }

    /// `onFeatures` hears what the host advertises in every session's hello reply, so a
    /// share whose owner turned Gram on (or a host that learned guest push) shows it on
    /// the next call without a new accept. `onAgentBinding` hears the host's current
    /// `agent.target` (and optional `agent.name`) on every returning hello reply, so a
    /// grant whose terminal was recreated rebinds automatically. `onFolderInfo` hears the
    /// folder metadata (`folder: { id, name, deleted }`) of each fresh handshake for dynamic
    /// folder shares, as a seed: a reused session never replays it (`agent.list` is newer).
    /// `statements` gives an account-bound share its statement for each hello; without one
    /// its calls fail with `.accountStatement(.signedOut)`, so every caller has to say.
    public func transport(
        identity: GuestIdentity, statements: GuestStatementSource?,
        connector: RelaySocketConnector = URLSessionRelayConnector(),
        onFeatures: (@Sendable (GuestFeatures) -> Void)? = nil,
        onAgentBinding: (@Sendable (GuestAgentBinding) -> Void)? = nil,
        onFolderInfo: (@Sendable (GuestFolderInfo) -> Void)? = nil
    ) -> RelayTransport {
        RelayTransport(guestID: guestID, endpoint: endpoint, identity: identity,
                       account: accountBound ? .bound(statements) : .plain,
                       connector: connector, onFeatures: onFeatures,
                       onAgentBinding: onAgentBinding, onFolderInfo: onFolderInfo)
    }
}

/// What a host offers this guest beyond the terminal and composer, from the hello reply's
/// `features` object. A host older than the object offers neither.
public struct GuestFeatures: Equatable, Hashable, Sendable {
    /// The owner shares the agent's Grams with this guest (`share_gram`).
    public var gram: Bool
    /// The host takes a guest device's push registration.
    public var push: Bool
    /// This grant is a dynamic folder share (`features.folder == true` or `folder` present).
    public var folder: Bool

    public static let none = GuestFeatures(gram: false, push: false, folder: false)

    public init(gram: Bool, push: Bool, folder: Bool = false) {
        self.gram = gram
        self.push = push
        self.folder = folder
    }

    /// Reads `features` from a decoded hello reply; anything missing or not a bool is off.
    public init(helloReply: [String: Any]) {
        let features = helloReply["features"] as? [String: Any]
        let hasFolder = (features?["folder"] as? Bool) ?? (helloReply["folder"] is [String: Any])
        self.init(gram: features?["gram"] as? Bool ?? false,
                  push: features?["push"] as? Bool ?? false,
                  folder: hasFolder)
    }

    /// Whether the host serves many requests on one session (`multi_request`, herdr #356).
    /// Read by the transport only: it is not a feature the app shows, compares or saves.
    static func multiRequest(helloReply: [String: Any]) -> Bool {
        (helloReply["features"] as? [String: Any])?["multi_request"] as? Bool ?? false
    }
}

/// The shared agent as the host's hello reply identifies it (`agent.target`, and optional
/// `agent.name`). When an owner recreates the shared agent in a new terminal, herdr rebinds
/// the grant to the new `terminal_id` and sends it in every returning guest handshake reply.
public struct GuestAgentBinding: Equatable, Hashable, Sendable {
    public static let maxTargetLength = 256

    /// The host-local terminal or pane id of the shared agent.
    public let target: String
    /// The shared agent's current name, if the host included a valid non-empty one.
    public let name: String?

    public init(target: String, name: String? = nil) {
        self.target = target
        self.name = name
    }

    /// Reads `agent` from a decoded hello reply. Returns nil when `agent` is absent or
    /// `agent.target` is missing, empty, or invalid, so an older host or malformed reply
    /// never clobbers a saved target.
    public init?(helloReply: [String: Any]) {
        guard let agent = helloReply["agent"] as? [String: Any],
              let target = Self.validTarget(agent["target"]) else { return nil }
        self.init(target: target, name: Self.validName(agent["name"]))
    }

    static func validTarget(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty,
              string.count <= maxTargetLength,
              !string.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
              })
        else { return nil }
        return string
    }

    static func validName(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        return DisplayLabel.validated(string, maxScalars: GuestInvite.maxLabelLength)
    }
}

/// Thread-safe, monotonically revisioned tracker for a guest grant's latest observed
/// `GuestAgentBinding`. Bumps `revision` atomically whenever the binding changes so
/// in-flight RPCs (`agent.list`, `gram.post`, terminal/chat actions) can detect whether
/// a concurrent handshake rebound or renamed the grant while they were running.
public final class GuestAgentBindingState: @unchecked Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let binding: GuestAgentBinding?
        public let revision: UInt64

        public init(binding: GuestAgentBinding?, revision: UInt64) {
            self.binding = binding
            self.revision = revision
        }
    }

    private let lock = NSLock()
    private var _binding: GuestAgentBinding?
    private var _revision: UInt64

    public init(_ initial: GuestAgentBinding? = nil) {
        _binding = initial
        _revision = initial == nil ? 0 : 1
    }

    public var latest: GuestAgentBinding? { lock.withLock { _binding } }
    public var revision: UInt64 { lock.withLock { _revision } }
    public var snapshot: Snapshot { lock.withLock { Snapshot(binding: _binding, revision: _revision) } }

    /// Records a binding observed from a returning handshake. Bumps `revision` atomically
    /// when the binding changes and returns `(snapshot, changed)`.
    @discardableResult
    public func record(_ binding: GuestAgentBinding) -> (snapshot: Snapshot, changed: Bool) {
        lock.withLock {
            if _binding == binding {
                return (Snapshot(binding: _binding, revision: _revision), false)
            }
            _binding = binding
            _revision &+= 1
            return (Snapshot(binding: _binding, revision: _revision), true)
        }
    }

    /// Updates the tracked name when `agent.list` learns a rename for the same target at
    /// `expectedRevision`, so later reads of `latest` do not revert a newer listed name back
    /// to an older hello's name. Does not bump `revision` (the target did not rebind).
    public func noteListedRename(target: String, name: String, at expectedRevision: UInt64) {
        guard let validName = GuestAgentBinding.validName(name) else { return }
        lock.withLock {
            guard _revision == expectedRevision, let current = _binding, current.target == target,
                  current.name != validName else { return }
            _binding = GuestAgentBinding(target: current.target, name: validName)
        }
    }
}

/// The outcome of resolving a guest share's `agent.list` against live rebind state.
public enum GuestSharedAgentListing: Equatable, Sendable {
    /// A listing consistent with `access` at `bindingRevision`. `shared` is nil only when
    /// the host genuinely did not list the shared agent at that stable binding.
    case resolved(access: GuestAccess, agents: [AgentInfo], shared: AgentInfo?, bindingRevision: UInt64)
    /// Concurrent handshakes rebound the grant while both the initial `agent.list` and its
    /// immediate retry were in flight; callers should leave availability/status unchanged
    /// until the next poll rather than publishing `.paused` or rolling back a rename.
    case superseded(access: GuestAccess, bindingRevision: UInt64)
}

extension GuestAccess {
    /// Fetches `agent.list` for a guest share and reconciles it with `bindingState`.
    ///
    /// If a concurrent handshake rebinds or renames the grant while `agent.list` is in
    /// flight, the returned list may belong to the previous terminal or name. Similarly, on
    /// a reused `multi_request` session, herdr reloads the grant before every request without
    /// a new returning Noise handshake — so a live rebind can return a non-empty list for the
    /// new terminal while `bindingState.revision` has not yet advanced. Rather than falsely
    /// reporting `.paused` / "Agent unavailable" or reverting a rename:
    /// - If `bindingState.revision` changed during `agent.list` and the returned list does
    ///   not already match the new binding's target (and hello name, if listed), retries
    ///   `agent.list` once immediately on the current binding (dropping any reused session
    ///   first when the list is non-empty and misses the target).
    /// - If `bindingState.revision` did not change, `shared` is nil, and the returned list
    ///   is non-empty (contradicting the cached target), drops any reused session and runs
    ///   one bounded confirmation `agent.list` over a fresh returning Noise handshake so a
    ///   live rebind updates `agent.target` cleanly.
    /// - If the retry finishes with a stable revision (or matches the newly observed
    ///   binding), returns `.resolved` (correctly reporting `shared == nil` when the target
    ///   is genuinely paused or still unmatched after confirmation).
    /// - If another rebind overtakes the retry too, returns `.superseded`.
    public static func fetchSharedAgentListing(
        client: HerdrClient,
        bindingState: GuestAgentBindingState,
        currentAccess: @Sendable () async -> GuestAccess,
        onBindingObserved: @Sendable (GuestAgentBinding, UInt64) async -> Void = { _, _ in }
    ) async throws -> GuestSharedAgentListing {
        for attempt in 0..<2 {
            let revBefore = bindingState.revision
            let agents = try await client.agentList()
            let poolRevAfter = client.currentAgentBindingRevision
            let after = bindingState.snapshot
            if let binding = after.binding, bindingState.revision == after.revision {
                await onBindingObserved(binding, after.revision)
            }
            let base = await currentAccess()
            let settled = bindingState.snapshot
            let current = base.effective(with: settled.binding)
            let byID = agents.first(where: current.isSharedAgent)

            // If a newer binding landed either during `agent.list` OR while suspended in
            // `onBindingObserved` / `currentAccess`, verify the listing against `settled`
            // and never commit or return `.resolved` for an overtaken snapshot.
            if settled.revision != revBefore || settled.revision != after.revision {
                let consistentWithNewBinding: Bool
                if let byID {
                    if let helloName = settled.binding?.name, let listedName = byID.name,
                       !listedName.isEmpty, listedName != helloName {
                        consistentWithNewBinding = false
                    } else {
                        consistentWithNewBinding = true
                    }
                } else {
                    consistentWithNewBinding = false
                }

                if !consistentWithNewBinding {
                    if attempt == 0 {
                        if byID == nil && !agents.isEmpty {
                            client.dropReusedSession()
                        }
                        client.noteAgentListChanged()
                        continue
                    }
                    let latest = bindingState.snapshot
                    return .superseded(access: base.effective(with: latest.binding), bindingRevision: latest.revision)
                }

                if settled.revision != after.revision,
                   let binding = settled.binding, bindingState.revision == settled.revision {
                    await onBindingObserved(binding, settled.revision)
                }
            }

            let shared = current.selectSharedAgent(in: agents)

            // On a reused multi_request session, herdr reloads the grant per request without
            // a new returning Noise handshake. A non-empty listing that misses our cached
            // target contradicts the cached binding; drop the reused session and confirm once
            // over a fresh handshake so a live rebind updates `agent.target` cleanly.
            if shared == nil && !agents.isEmpty && attempt == 0 {
                client.dropReusedSession()
                client.noteAgentListChanged()
                continue
            }

            // Final gate right before returning `.resolved`: if a newer binding landed across
            // any suspension or check above, retry once (attempt 0) or return `.superseded`.
            let finalSnap = bindingState.snapshot
            if finalSnap.revision != settled.revision {
                let updated = base.effective(with: finalSnap.binding)
                if attempt == 0 {
                    if !agents.contains(where: updated.isSharedAgent) && !agents.isEmpty {
                        client.dropReusedSession()
                    }
                    client.noteAgentListChanged()
                    continue
                }
                return .superseded(access: updated, bindingRevision: finalSnap.revision)
            }

            if let renamed = current.renamed(listing: agents) {
                client.noteListedAgentRename(
                    target: renamed.agentTarget, name: renamed.agentName,
                    atPoolRevision: poolRevAfter)
            }

            return .resolved(access: current, agents: agents, shared: shared, bindingRevision: settled.revision)
        }
        let snap = bindingState.snapshot
        return .superseded(access: await currentAccess().effective(with: snap.binding), bindingRevision: snap.revision)
    }
}

public enum GuestSession {
    /// The guest's first message inside the Noise channel (herdr src/guest/mod.rs). An accept
    /// redeems `invite_id` and `secret`; a returning hello names `guest_id`. `account` is the
    /// account's statement for the host (an account-bound share); `device` names this device
    /// in the owner's list (an accept, or an account share's first open here). Absent fields
    /// are left out.
    struct Hello: Encodable {
        let v = 1
        var inviteID: String?
        var secret: String?
        var guestID: String?
        var device: String?
        var account: String?

        enum CodingKeys: String, CodingKey {
            case v, secret, device, account
            case inviteID = "invite_id"
            case guestID = "guest_id"
        }

        static func accept(_ invite: GuestInvite, device: String, account: String?) -> Hello {
            Hello(inviteID: invite.inviteID, secret: invite.secret, device: device, account: account)
        }

        static func returning(_ guestID: String, account: String?, device: String? = nil) -> Hello {
            Hello(guestID: guestID, device: device, account: account)
        }
    }

    /// What the guest knows of a grant before the host answers: the invite's labels, or the
    /// account item's for a share opened from the account. The host's reply wins where it
    /// names something.
    struct ExpectedGrant {
        /// The grant a returning hello selected: the reply must name it.
        var guestID: String?
        /// Nil when only the host can say (a share opened from the account).
        var guestName: String?
        var machineLabel: String
        var ownerName: String
        var agentName: String
        var folderID: String?
        var folderName: String?

        init(guestID: String? = nil, guestName: String?, machineLabel: String, ownerName: String,
             agentName: String, folderID: String? = nil, folderName: String? = nil) {
            self.guestID = guestID
            self.guestName = guestName
            self.machineLabel = machineLabel
            self.ownerName = ownerName
            self.agentName = agentName
            self.folderID = folderID
            self.folderName = folderName
        }

        init(_ invite: GuestInvite) {
            self.init(guestName: invite.guestName, machineLabel: invite.machineLabel,
                      ownerName: invite.ownerName, agentName: invite.agentName ?? "",
                      folderID: invite.folderID, folderName: invite.folderName)
        }
    }

    /// Redeems `invite` with this device's key. The host binds the key to the guest
    /// it creates, so every later connection with the same key is this guest.
    ///
    /// With `bindToAccount` the hello also carries the signed-in account's statement for
    /// this device at the invite's host (`statements`), so the share belongs to the account
    /// and opens on its other devices. That needs an invite with `"acct": 1`; when no
    /// statement can be had it throws `GuestError.accountStatement` and redeems nothing,
    /// rather than redeeming a plain share instead.
    public static func accept(
        _ invite: GuestInvite, identity: GuestIdentity, device: String = "iPhone",
        bindToAccount: Bool = false, statements: GuestStatementSource? = nil,
        now: Date = Date(), connector: RelaySocketConnector = URLSessionRelayConnector()
    ) async throws -> GuestAccess {
        if invite.isExpired(now: now) { throw GuestInvite.Failure.expired }
        let endpoint = RelayEndpoint(relay: invite.relay, hostID: invite.hostID, hostPublicKey: invite.hostPublicKey)
        var account: String?
        if bindToAccount {
            guard invite.acceptsAccount else { throw GuestError.accountStatement(.notOffered) }
            account = try await GuestStatements.fetch(for: invite.hostID, from: statements).jws
        }
        let hello = try JSONEncoder().encode(Hello.accept(invite, device: device, account: account))
        let session = try await RelaySession.open(endpoint: endpoint, identity: identity, hello: hello, connector: connector)
        session.close()
        return try access(from: session.reply, expecting: ExpectedGrant(invite), endpoint: endpoint, now: now,
                          accountBound: account != nil)
    }

    /// The grant the host's hello reply describes. Throws `GuestError.revoked` when the reply
    /// names another grant than the one selected.
    static func access(
        from reply: [String: Any], expecting expected: ExpectedGrant, endpoint: RelayEndpoint, now: Date,
        accountBound: Bool
    ) throws -> GuestAccess {
        func text(_ value: Any?) -> String? {
            guard let string = value as? String, !string.isEmpty else { return nil }
            return string
        }
        guard let guestID = text(reply["guest_id"]),
              let guestName = text(reply["name"]) ?? expected.guestName else {
            throw GuestError.secureChannelFailed("the host's answer is incomplete")
        }
        if let selected = expected.guestID, guestID != selected { throw GuestError.revoked }

        let folderInfo = GuestFolderInfo(helloReply: reply)
        let features = GuestFeatures(helloReply: reply)
        if folderInfo != nil || features.folder || expected.folderID != nil {
            guard let folderID = folderInfo?.id ?? expected.folderID else {
                throw GuestError.secureChannelFailed("the host's answer is incomplete")
            }
            let resolvedFolderName: String
            if let liveName = folderInfo?.name, !liveName.isEmpty {
                resolvedFolderName = liveName
            } else if let expectedFolderName = expected.folderName, !expectedFolderName.isEmpty {
                resolvedFolderName = expectedFolderName
            } else if !expected.agentName.isEmpty {
                resolvedFolderName = expected.agentName
            } else {
                resolvedFolderName = folderID
            }
            return GuestAccess(
                guestID: guestID,
                guestName: guestName,
                machineLabel: text(reply["machine_label"]) ?? expected.machineLabel,
                ownerName: text(reply["owner_name"]) ?? expected.ownerName,
                agentName: "",
                agentTarget: "",
                endpoint: endpoint,
                acceptedAt: now,
                accountBound: accountBound,
                folderID: folderID,
                folderName: resolvedFolderName,
                folderDeleted: folderInfo?.deleted ?? false)
        }

        let agent = reply["agent"] as? [String: Any]
        guard let target = GuestAgentBinding.validTarget(agent?["target"]) else {
            throw GuestError.secureChannelFailed("the host's answer is incomplete")
        }
        return GuestAccess(
            guestID: guestID,
            guestName: guestName,
            machineLabel: text(reply["machine_label"]) ?? expected.machineLabel,
            ownerName: text(reply["owner_name"]) ?? expected.ownerName,
            agentName: GuestAgentBinding.validName(agent?["name"]) ?? expected.agentName,
            agentTarget: target,
            endpoint: endpoint,
            acceptedAt: now,
            accountBound: accountBound)
    }
}

/// Where a guest gets this account's statements for hosts (DESIGN §3.3): the app's
/// `StatementCache`, which keeps each one until less than two minutes remain.
public protocol GuestStatementSource: Sendable {
    /// A statement saying this device's guest key belongs to the account, for `host`.
    func statement(for host: String) async throws -> StatementCache.Statement
}

extension StatementCache: GuestStatementSource {}

enum GuestStatements {
    /// The statement for `host`, or `GuestError.accountStatement` saying why there is none.
    static func fetch(for host: String, from source: GuestStatementSource?) async throws -> StatementCache.Statement {
        guard let source else { throw GuestError.accountStatement(.signedOut) }
        do {
            return try await source.statement(for: host)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GuestError.accountStatement(AccountStatementFailure(error))
        }
    }

    /// herdr's in-band refresh (src/guest/link/session.rs `Refresh`): one whole transport
    /// message of an account-bound session, which the host checks and never forwards to the API.
    static func refreshMessage(_ jws: String) -> Data {
        // A JSON string of the statement; a JWS is base64url and dots, so this only quotes it.
        let quoted = (try? JSONSerialization.data(withJSONObject: jws, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
            ?? Data("\"\"".utf8)
        return Data(#"{"t":"account.refresh","account":"#.utf8) + quoted + Data("}".utf8)
    }
}
