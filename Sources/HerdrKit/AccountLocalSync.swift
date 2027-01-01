import Foundation

/// A saved machine as the account sync sees it: the fields the app keeps beside its secret.
/// `address` is the saved address as typed (`host`, `host:port`, `[v6]:port`).
public struct LocalMachine: Equatable, Sendable {
    public var id: UUID
    public var address: String
    public var username: String
    public var nickname: String?
    public var authKind: SyncHost.AuthKind

    public init(id: UUID, address: String, username: String, nickname: String?, authKind: SyncHost.AuthKind) {
        self.id = id
        self.address = address
        self.username = username
        self.nickname = nickname
        self.authKind = authKind
    }
}

/// A saved prompt as the account sync sees it.
public struct LocalPrompt: Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var text: String

    public init(id: UUID, title: String, text: String) {
        self.id = id
        self.title = title
        self.text = text
    }
}

/// The app's own copies of what syncs (saved machines, prompts, and allowlisted settings), as
/// `AccountLocalSync` reads and changes them. The secrets stay behind this protocol: the sync only
/// asks whether one is here.
@MainActor
public protocol AccountLocalStore: AnyObject {
    var machines: [LocalMachine] { get }
    var prompts: [LocalPrompt] { get }
    /// Non-secret settings explicitly stored on this device, keyed by sync setting id.
    /// Absent keys mean unset defaults, so a fresh device adopts the account's copy instead of
    /// pushing defaults over it.
    var settings: [String: SyncValue] { get }
    /// Whether this device holds machine `id`'s secret of `kind`.
    func hasSecret(_ id: UUID, kind: SyncHost.AuthKind) -> Bool
    /// Adds the machine, or updates the one with its id. Never touches a secret.
    func putMachine(_ machine: LocalMachine)
    /// Moves machine `id`, and its secret, to `newID`. False changes nothing.
    func moveMachine(_ id: UUID, to newID: UUID) -> Bool
    /// Folds machine `duplicate` into `kept` (keeping whichever secret is here). False changes nothing.
    func mergeMachine(_ duplicate: UUID, into kept: UUID) -> Bool
    /// Removes the machine and its secret. False changes nothing.
    func removeMachine(_ id: UUID) -> Bool
    func setPrompts(_ prompts: [LocalPrompt])
    /// Applies one synced setting pulled from the account.
    func setSetting(_ key: String, value: SyncValue)
    /// Clears one synced setting removed (tombstoned) on the account, restoring the local default.
    func removeSetting(_ key: String)
    /// The ids this device held in step with the account at the end of the last sync: only
    /// these, when missing here, count as deleted here.
    var heldMachineIDs: Set<String> { get set }
    var heldPromptIDs: Set<String> { get set }
    /// The last setting values this device actually synced (applied locally or confirmed on the
    /// account). Used for 3-way setting merge so disabled pulls, tombstones, explicit first-contact
    /// choices, and refused edits all resolve accurately.
    var syncedSettingsBaseline: [String: SyncValue] { get set }
    /// Setting values retained from a previous signed-in session across sign-out. On the next
    /// sign-in, any local setting still equal to its retained value is treated as retained rather
    /// than a fresh local edit so reconnecting adopts newer account values instead of republishing
    /// stale pre-sign-out settings.
    var retainedSyncedSettings: [String: SyncValue] { get set }
}

/// What one sync did, for the account screen and its notices.
public struct AccountSyncSummary: Equatable, Sendable {
    public var date = Date()
    public var machinesAdded = 0
    public var machinesMerged = 0
    public var machinesRemoved = 0
    public var machinesPushed = 0
    public var promptsChanged = 0
    public var settingsChanged = 0
    /// One line per item the account didn't take: refused as invalid, or holding something that
    /// looks like a secret (DESIGN #698 §5.4), which never leaves the device.
    public var rejected: [String] = []
    /// Edits made on another device at the same time; the account's copy was kept.
    public var conflicts = 0
    public var overQuota = false
    /// Machines the account holds under another id that couldn't move to it here.
    public var adoptFailures = 0

    public init() {}

    /// The notice to show, or nil when everything went through.
    public var problems: String? {
        var lines = rejected
        if conflicts > 0 {
            lines.append("\(conflicts) change\(conflicts == 1 ? " was" : "s were") also made on another device at the same time. The account's copy was kept here.")
        }
        if overQuota {
            lines.append("Your account is full (2,000 items). Remove some machines or prompts to sync the rest.")
        }
        if adoptFailures > 0 {
            lines.append("\(adoptFailures) machine\(adoptFailures == 1 ? "" : "s") couldn't take the account's copy: the Keychain refused. Sync tries again next time.")
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }

    mutating func absorb(_ report: SyncReport) {
        // Share metadata backfills and automatic auth-kind corrections are not user edits.
        conflicts += report.conflicts.count { $0.local.key.collection != .shares && !$0.isAuthCorrection }
        overQuota = overQuota || report.overQuota
        for rejection in report.rejected {
            rejected.append(Self.describe(rejection.change.key, body: rejection.change.body,
                                          error: .invalid(field: rejection.field)))
        }
    }

    /// Adds a later step's summary of the same sync (the shares after the machines and
    /// prompts): its counts and problems join this one's; the date stays this one's.
    public mutating func absorb(_ other: AccountSyncSummary) {
        machinesAdded += other.machinesAdded
        machinesMerged += other.machinesMerged
        machinesRemoved += other.machinesRemoved
        machinesPushed += other.machinesPushed
        promptsChanged += other.promptsChanged
        settingsChanged += other.settingsChanged
        rejected += other.rejected
        conflicts += other.conflicts
        overQuota = overQuota || other.overQuota
        adoptFailures += other.adoptFailures
    }

    static func describe(_ key: SyncKey, body: SyncBody?, error: SyncError) -> String {
        let name: String
        switch body {
        case .host(let host)?: name = "Machine “\(host.nickname ?? host.host)”"
        case .prompt(let prompt)?: name = "Prompt “\(prompt.title ?? String(prompt.text.prefix(24)))”"
        case .share(let share)?: name = "Share “\(share.agentName ?? "agent") on \(share.machineLabel ?? "a shared machine")”"
        default:
            switch key.collection {
            case .hosts: name = "A machine"
            case .shares: name = "A share"
            case .settings:
                switch key.id {
                case SyncVoiceSettingKey.engine: name = "Voice engine"
                case SyncVoiceSettingKey.openRouterModel: name = "Voice model"
                case SyncVoiceSettingKey.dictionary: name = "Voice dictionary"
                default: name = "Setting “\(key.id)”"
                }
            default: name = "A prompt"
            }
        }
        switch error {
        case .secretLike(let field):
            return "\(name) wasn't synced: its \(field) looks like it holds a key or password, and those never leave this device."
        case .invalid(let field):
            return "\(name) wasn't synced: the account doesn't accept its \(field)."
        case .tooLarge:
            return "\(name) wasn't synced: it's too large."
        }
    }
}

/// One sync of saved machines and prompts with the HerdrUp account (DESIGN #698 §5):
///
/// 1. Local edits since the last sync are staged: a machine or prompt that differs from the
///    account's copy is pushed, one removed here is deleted there.
/// 2. `SyncEngine.sync()` pushes and pulls.
/// 3. The account's copy is merged into the local store by the host identity rule
///    (`SyncHostMerge`): a local machine matching an account machine takes the account's id,
///    of two account items for one machine the lower rev is kept, a second local copy is merged
///    into the first. Local machines the account doesn't know are staged and pushed by a second
///    `sync()`. On a first sign-in that is "pull first, adopt, then push the rest". Merge any
///    further changes that second pull saw too, leaving follow-up writes for the next run.
///
/// - **Secrets stay reachable.** A machine keeps the auth kind whose secret this device holds;
///   when the account names a kind whose store is empty here, the local kind stays and is
///   pushed back as the newer value.
/// - **Edits made during the sync win.** What the store holds is snapshotted before staging;
///   anything that differs from that snapshot once the network part is done was edited
///   meanwhile, and the merge leaves it alone. The next run (`AccountSyncLoop` queues one)
///   stages it.
@MainActor
public struct AccountLocalSync {
    public let engine: SyncEngine
    public let store: AccountLocalStore
    /// Which `settings` keys to sync in this run (empty when the live service does not advertise
    /// support for them yet).
    public let syncedSettingKeys: Set<String>
    /// Told when the run starts and stops writing to the store, so those writes aren't taken
    /// for local edits.
    public let applying: (Bool) -> Void

    public init(
        engine: SyncEngine,
        store: AccountLocalStore,
        syncedSettingKeys: Set<String> = [],
        applying: @escaping (Bool) -> Void = { _ in }
    ) {
        self.engine = engine
        self.store = store
        self.syncedSettingKeys = syncedSettingKeys
        self.applying = applying
    }

    /// Shares use the newly merged mirror. A failure there also prevents the caller from
    /// displaying this run's conflict notice.
    public func run(then syncShares: (@MainActor () async throws -> AccountSyncSummary)? = nil) async throws -> AccountSyncSummary {
        var summary = AccountSyncSummary()
        await engine.setEnabledOptInSettingKeys(syncedSettingKeys)
        // Left when the app ended before the last run could.
        try await adoptAgreedSettings()
        let before = await engine.currentState
        summary.conflicts = before.unreportedConflicts ?? 0
        var local = snapshot()
        var edits = Edits()
        try await stageMachineEdits(local.machines, held: store.heldMachineIDs.union(await engine.landedMachines()),
                                    prior: before, edits: &edits, into: &summary)
        let heldPrompts = store.heldPromptIDs.union(await engine.landedPrompts().keys)
        try await stagePromptEdits(local.prompts, held: heldPrompts, refused: before.refusedPrompts,
                                   edits: &edits, into: &summary)
        edits.refusedSettings = try await stageSettingEdits(
            local.settings, baseline: local.baseline, retained: local.retained, into: &summary
        )
        let first = try await syncEngine(into: &summary)
        func known(_ collection: SyncCollection) -> Set<String> {
            Set(before.items.lazy.filter {
                $0.key.collection == collection && !($0.deleted && before.editedAfterRemoval?.contains($0.key) == true)
            }.map(\.key.id))
        }
        let staged = try await merge(
            first, knownHosts: known(.hosts), knownPrompts: known(.prompts),
            local: &local, edits: &edits, into: &summary
        )
        if staged {
            // A second pull advances the same cursor. Leaving its changes only in the mirror
            // would make the next run push the old local copies as fresh edits.
            let second = try await syncEngine(into: &summary)
            if !second.report.changed.isEmpty || !second.report.removed.isEmpty || !second.report.conflicts.isEmpty {
                _ = try await merge(second, knownHosts: store.heldMachineIDs, knownPrompts: store.heldPromptIDs,
                                    local: &local, edits: &edits, into: &summary)
            }
        }
        let conflicts = summary.conflicts
        if let syncShares { summary.absorb(try await syncShares()) }
        if conflicts > 0 { try await engine.reportedConflicts(conflicts) }
        return summary
    }

    private struct Snapshot {
        let machines: [LocalMachine]
        let prompts: [LocalPrompt]
        let settings: [String: SyncValue]
        let baseline: [String: SyncValue]
        let retained: [String: SyncValue]
    }

    private func snapshot() -> Snapshot {
        Snapshot(machines: store.machines, prompts: store.prompts,
                 settings: syncedSettingKeys.isEmpty ? [:] : store.settings.filter { syncedSettingKeys.contains($0.key) },
                 baseline: syncedSettingKeys.isEmpty ? [:] : store.syncedSettingsBaseline,
                 retained: syncedSettingKeys.isEmpty ? [:] : store.retainedSyncedSettings)
    }

    /// Keep edits made during either network wait, including deletions made before the first merge.
    private struct Edits {
        var machines: Set<UUID> = []
        var prompts: Set<UUID> = []
        var settings: Set<String> = []
        var refusedSettings: Set<String> = []

        mutating func refuse(_ key: SyncKey) {
            switch key.collection {
            case .settings: refusedSettings.insert(key.id)
            case .hosts: if let id = UUID(uuidString: key.id) { machines.insert(id) }
            case .prompts: if let id = UUID(uuidString: key.id) { prompts.insert(id) }
            case .shares, .agentPrefs: break
            }
        }

        func survivingEdits(in local: Snapshot, state: SyncState, creates: [(SyncKey, SyncBody)]) -> Set<SyncKey> {
            guard !machines.isEmpty || !prompts.isEmpty || state.editedAfterRemoval != nil || !creates.isEmpty else { return [] }
            // A create over a tombstone is also a restore. Remember it before clearing
            // refused copies so an unanswered push can still retry after pruning.
            var keys = Set(creates.lazy.map(\.0))
            for host in local.machines {
                let key = SyncKey(.hosts, AccountLocalSync.id(host.id))
                if machines.contains(host.id) || state.editedAfterRemoval?.contains(key) == true { keys.insert(key) }
            }
            for prompt in local.prompts {
                let key = SyncKey(.prompts, AccountLocalSync.id(prompt.id))
                if prompts.contains(prompt.id) || state.editedAfterRemoval?.contains(key) == true { keys.insert(key) }
            }
            return keys.intersection(state.items.lazy.filter(\.deleted).map(\.key))
        }
    }

    private func merge(_ result: (report: SyncReport, agreed: [String: AgreedSetting]),
                       knownHosts: Set<String>, knownPrompts: Set<String>, local: inout Snapshot,
                       edits: inout Edits, into summary: inout AccountSyncSummary) async throws -> Bool {
        // A refused local create disappearing from the pending overlay is not a remote deletion.
        for rejection in result.report.rejected { edits.refuse(rejection.change.key) }
        // An earlier push without an answer landed only now: what is here since is newer.
        let landed = await engine.landedMachines()
        var staged = try await stageMachineEdits(store.machines.filter { landed.contains(Self.id($0.id)) },
                                                 held: landed, edits: &edits, into: &summary)
        let landedPrompts = await engine.landedPrompts()
        if !landedPrompts.isEmpty,
           try await stagePromptEdits(store.prompts.filter { landedPrompts[Self.id($0.id)] != nil },
                                      held: Set(landedPrompts.keys), refused: nil, edits: &edits, into: &summary) { staged = true }

        let hostMirror = await engine.items(in: .hosts)
        let promptMirror = await engine.items(in: .prompts)
        let settingMirror = syncedSettingKeys.isEmpty ? [] : await engine.items(in: .settings)
        let afterState = await engine.currentState
        let pendingSettings = syncedSettingKeys.isEmpty
            ? Set<String>()
            : Set(afterState.pending.filter { $0.key.collection == .settings }.map(\.key.id))
        let tombstonedSettings = syncedSettingKeys.isEmpty
            ? Set<String>()
            : Set(afterState.items.filter { $0.deleted && $0.key.collection == .settings }.map(\.key.id))
        // No await from here to the end of the merge: what was edited meanwhile is known, and
        // nothing more can be edited before the merge has written.
        let now = snapshot()
        edits.machines.formUnion(Self.dirty(before: local.machines, now: now.machines, id: \.id))
        edits.prompts.formUnion(Self.dirty(before: local.prompts, now: now.prompts, id: \.id))
        edits.settings.formUnion(Set(local.settings.keys).union(now.settings.keys).filter {
            local.settings[$0] != now.settings[$0]
        })
        var knownHosts = knownHosts
        var knownPrompts = knownPrompts
        if let marked = afterState.editedAfterRemoval {
            for item in afterState.items where marked.contains(item.key) {
                // A push can discover the deletion of a confirmed upload during
                // this run. Its later edit needs restoring, not deleting locally.
                if item.deleted {
                    if item.key.collection == .hosts { knownHosts.remove(item.key.id) }
                    if item.key.collection == .prompts { knownPrompts.remove(item.key.id) }
                    continue
                }
                // A recreation before the restore was staged had no push conflict
                // to tell the user why the account copy won.
                guard let id = UUID(uuidString: item.key.id),
                      !afterState.pending.contains(where: { $0.key == item.key }) else { continue }
                switch item.body {
                case .host(let host)? where !edits.machines.contains(id):
                    if let local = now.machines.first(where: { $0.id == id }), !Self.sameFields(local, host) {
                        summary.conflicts += 1
                    }
                case .prompt(let prompt)? where !edits.prompts.contains(id):
                    if let local = now.prompts.first(where: { $0.id == id }), !Self.sameFields(local, prompt) {
                        summary.conflicts += 1
                    }
                default: break
                }
            }
        }
        applying(true)
        var creates: [(SyncKey, SyncBody)] = []
        var changes = mergeMachines(hostMirror, known: knownHosts, refused: afterState.refusedMachines,
                                    dirty: edits.machines, creates: &creates, into: &summary)
        mergePrompts(promptMirror, known: knownPrompts, refused: afterState.refusedPrompts,
                     dirty: edits.prompts, creates: &creates, into: &summary)
        changes += mergeSettings(
            settingMirror,
            agreed: result.agreed,
            baseline: local.baseline,
            retained: local.retained,
            tombstoned: tombstonedSettings,
            dirty: edits.settings,
            refused: edits.refusedSettings,
            pending: pendingSettings,
            local: now.settings,
            into: &summary
        )
        applying(false)
        local = snapshot()

        let surviving = edits.survivingEdits(in: local, state: afterState, creates: creates)
        try await engine.recordMerge(refused: afterState.refusedPrompts, refusedMachines: afterState.refusedMachines,
                                     editedAfterRemoval: surviving, conflicts: summary.conflicts)
        for (key, body) in creates {
            if try await stage(key, body, baseRev: await engine.serverRev(key), into: &summary) { staged = true }
            else { edits.refuse(key) }
        }
        for (key, body) in changes {
            // An auth-kind correction carries the other fields from the pull. Never
            // write them back over a newer account copy, even on a later retry.
            let correction = key.collection == .hosts && body != nil
            let base = correction ? (afterState.items.first { $0.key == key }?.rev ?? 0) : nil
            if try await stage(key, body, baseRev: base, authCorrection: correction, into: &summary) { staged = true }
            else { edits.refuse(key) }
        }

        // In step: what the merge left here and the account holds, or will once the changes just
        // staged arrive, plus what was deleted here during the sync (still to be deleted there by
        // the next run). Kept before the push: its answer can be lost.
        let accountHosts = Set(await engine.items(in: .hosts).map(\.key.id))
        let accountPrompts = Set(await engine.items(in: .prompts).map(\.key.id))
        store.heldMachineIDs = Set(local.machines.map { Self.id($0.id) })
            .union(edits.machines.map(Self.id)).intersection(accountHosts)
        store.heldPromptIDs = Set(local.prompts.map { Self.id($0.id) })
            .union(edits.prompts.map(Self.id)).intersection(accountPrompts)
        return staged
    }

    /// One `engine.sync()`. What it learned about the agreed settings is in the store's baseline
    /// afterwards, also when it failed: a push may have been written before the pull failed, or
    /// have had no answer.
    private func syncEngine(into summary: inout AccountSyncSummary) async throws -> (report: SyncReport, agreed: [String: AgreedSetting]) {
        let report: SyncReport
        do {
            report = try await engine.sync()
        } catch {
            try? await adoptAgreedSettings()
            throw error
        }
        summary.absorb(report)
        return (report, try await adoptAgreedSettings())
    }

    /// Moves `SyncState.agreedSettings` into the store's baseline, and returns it.
    @discardableResult
    private func adoptAgreedSettings() async throws -> [String: AgreedSetting] {
        let agreed = await engine.settledAgreedSettings()
        guard !agreed.isEmpty else { return [:] }
        var baseline = store.syncedSettingsBaseline
        var retained = store.retainedSyncedSettings
        for (key, setting) in agreed {
            baseline[key] = setting.value
            retained.removeValue(forKey: key)
        }
        store.syncedSettingsBaseline = baseline
        store.retainedSyncedSettings = retained
        try await engine.forgetAgreedSettings(agreed)
        return agreed
    }

    /// A deletion applies to a known item or the exact copy the account refused,
    /// never to an edit made after that refusal.
    private static func deletionApplies(_ id: String, known: Set<String>, matchesRefused: Bool?) -> Bool {
        matchesRefused ?? known.contains(id)
    }

    // MARK: Machines

    /// Stages the `machines` that differ from the account's copy, and a delete of each one in
    /// `held` that is not among them. Returns whether anything was staged.
    @discardableResult
    private func stageMachineEdits(_ machines: [LocalMachine], held: Set<String>, prior: SyncState? = nil,
                                   edits: inout Edits, into summary: inout AccountSyncSummary) async throws -> Bool {
        var staged = false
        let mirror = Dictionary(await engine.items(in: .hosts).map { ($0.key.id, $0) }) { first, _ in first }
        var local: Set<String> = []
        for machine in machines {
            let id = Self.id(machine.id)
            local.insert(id)
            if let rejected = prior?.refusedMachines?[id], Self.sameFields(machine, rejected) {
                if prior?.refusedAuthCorrections?.contains(id) != true { summary.conflicts += 1 }
                continue
            }
            guard !edits.machines.contains(machine.id), case .host(let remote)? = mirror[id]?.body,
                  !Self.sameFields(machine, remote), let body = Self.syncBody(machine, label: remote.label) else { continue }
            let key = SyncKey(.hosts, id)
            let base = await engine.pendingEditBase(key)
            if try await stage(key, .host(body), baseRev: base, into: &summary) { staged = true }
            else { edits.refuse(key) }
        }
        for id in held where !local.contains(id) && mirror[id] != nil {
            if try await stage(SyncKey(.hosts, id), nil, into: &summary) { staged = true }
        }
        return staged
    }

    /// Writes the account's machines into the store; returns the changes to push.
    private func mergeMachines(_ mirror: [SyncItem], known: Set<String>, refused: [String: SyncHost]?,
                               dirty: Set<UUID>, creates: inout [(SyncKey, SyncBody)],
                               into summary: inout AccountSyncSummary) -> [(SyncKey, SyncBody?)] {
        let dirtyIDs = Set(dirty.map(Self.id))
        let mirror = mirror.filter { !dirtyIDs.contains($0.key.id) }
        let byID = Dictionary(mirror.map { ($0.key.id, $0) }) { first, _ in first }
        let machines = store.machines.filter { !dirty.contains($0.id) }.compactMap { machine -> (LocalMachine, SyncHostMerge.Local)? in
            guard let body = Self.syncBody(machine, label: nil) else { return nil }
            return (machine, SyncHostMerge.Local(id: Self.id(machine.id), body: body))
        }
        var known = known
        if let refused {
            for (machine, local) in machines {
                guard let rejected = refused[local.id] else { continue }
                if Self.deletionApplies(local.id, known: known, matchesRefused: Self.sameFields(machine, rejected)) {
                    known.insert(local.id)
                } else {
                    known.remove(local.id)
                }
            }
        }
        let plan = SyncHostMerge.plan(local: machines.map { $0.1 }, mirror: mirror, known: known)
        var changes: [(SyncKey, SyncBody?)] = plan.delete.map { (SyncKey(.hosts, $0), nil) }

        func applyRemote(_ remote: SyncHost, onto machine: LocalMachine, label: String?) {
            let (merged, pushBack) = Self.merged(remote, onto: machine) { store.hasSecret(machine.id, kind: $0) }
            if merged != machine { store.putMachine(merged) }
            if pushBack, let body = Self.syncBody(merged, label: label) {
                changes.append((SyncKey(.hosts, Self.id(merged.id)), .host(body)))
            }
        }

        var finalID: [Int: UUID] = [:]
        for index in plan.matched {
            let machine = machines[index].0
            finalID[index] = machine.id
            if case .host(let remote)? = byID[machines[index].1.id]?.body {
                applyRemote(remote, onto: machine, label: remote.label)
            }
        }
        for (index, id) in plan.adopt.sorted(by: { $0.key < $1.key }) {
            var machine = machines[index].0
            guard let uuid = UUID(uuidString: id), store.moveMachine(machine.id, to: uuid) else {
                summary.adoptFailures += 1
                continue
            }
            machine.id = uuid
            finalID[index] = uuid
            summary.machinesMerged += 1
            if case .host(let remote)? = byID[id]?.body { applyRemote(remote, onto: machine, label: remote.label) }
        }
        for (index, holder) in plan.duplicates.sorted(by: { $0.key < $1.key }) {
            guard let kept = finalID[holder] else { continue }
            if store.mergeMachine(machines[index].0.id, into: kept) { summary.machinesMerged += 1 }
        }
        for index in plan.gone {
            if store.removeMachine(machines[index].0.id) { summary.machinesRemoved += 1 }
        }
        for id in plan.added {
            guard let uuid = UUID(uuidString: id), case .host(let remote)? = byID[id]?.body else { continue }
            store.putMachine(LocalMachine(id: uuid, address: Self.address(remote), username: remote.username,
                                          nickname: Self.nickname(remote.nickname), authKind: remote.authKind ?? .key))
            summary.machinesAdded += 1
        }
        for index in plan.push {
            let local = machines[index].1
            creates.append((SyncKey(.hosts, local.id), .host(local.body)))
            summary.machinesPushed += 1
        }
        return changes
    }

    /// The account's fields over a local machine. The auth kind follows the secret actually
    /// here (`SyncHostMerge.authKind`), and the address keeps how it was typed when it names
    /// the same endpoint. `pushBack`: the local kind won, so the account should learn it.
    static func merged(_ remote: SyncHost, onto machine: LocalMachine,
                       hasSecret: (SyncHost.AuthKind) -> Bool) -> (LocalMachine, pushBack: Bool) {
        let auth = SyncHostMerge.authKind(account: remote.authKind, local: machine.authKind, hasSecret: hasSecret)
        var merged = machine
        if HostEndpoint.parse(machine.address) != endpoint(remote) { merged.address = address(remote) }
        merged.username = remote.username
        merged.nickname = nickname(remote.nickname)
        merged.authKind = auth.kind
        return (merged, auth.pushBack)
    }

    // MARK: Prompts

    /// Stages the `prompts` that differ from the account's copy, and a delete of each one in `held`
    /// that is not among them. Returns whether anything was staged.
    @discardableResult
    private func stagePromptEdits(_ prompts: [LocalPrompt], held: Set<String>, refused: [String: SyncPrompt]?,
                                  edits: inout Edits, into summary: inout AccountSyncSummary) async throws -> Bool {
        var staged = false
        let mirror = Dictionary(await engine.items(in: .prompts).map { ($0.key.id, $0) }) { first, _ in first }
        var local: Set<String> = []
        for prompt in prompts {
            let id = Self.id(prompt.id)
            local.insert(id)
            if let rejected = refused?[id], Self.sameFields(prompt, rejected) {
                // A previous run ended before the merge. Show its notice on recovery.
                summary.conflicts += 1
                continue
            }
            guard !edits.prompts.contains(prompt.id), let item = mirror[id], case .prompt(let remote)? = item.body,
                  !Self.sameFields(prompt, remote) else { continue }
            let base = await engine.pendingEditBase(item.key) ?? item.rev
            if try await stage(item.key, .prompt(Self.syncBody(prompt, order: remote.order)),
                               baseRev: base, into: &summary) {
                staged = true
            } else {
                edits.refuse(item.key)
            }
        }
        for id in held where !local.contains(id) && mirror[id] != nil {
            if try await stage(SyncKey(.prompts, id), nil, into: &summary) { staged = true }
        }
        return staged
    }

    private func mergePrompts(_ mirror: [SyncItem], known: Set<String>, refused: [String: SyncPrompt]?,
                              dirty: Set<UUID>, creates: inout [(SyncKey, SyncBody)],
                              into summary: inout AccountSyncSummary) {
        let dirtyIDs = Set(dirty.map(Self.id))
        var remote: [String: SyncPrompt] = [:]
        for item in mirror where !dirtyIDs.contains(item.key.id) {
            if case .prompt(let body)? = item.body { remote[item.key.id] = body }
        }
        var next: [LocalPrompt] = []
        var toPush: [LocalPrompt] = []
        var changed = 0
        for prompt in store.prompts {
            let id = Self.id(prompt.id)
            if dirty.contains(prompt.id) {
                next.append(prompt)
            } else if let body = remote.removeValue(forKey: id) {
                let merged = Self.localPrompt(id: prompt.id, body)
                if merged != prompt { changed += 1 }
                next.append(merged)
            } else if Self.deletionApplies(id, known: known, matchesRefused: refused?[id].map({ Self.sameFields(prompt, $0) })) {
                changed += 1
            } else {
                next.append(prompt)
                toPush.append(prompt)
            }
        }
        for (id, body) in remote.sorted(by: { ($0.value.order ?? .infinity, $0.key) < ($1.value.order ?? .infinity, $1.key) }) {
            guard let uuid = UUID(uuidString: id) else { continue }
            next.append(Self.localPrompt(id: uuid, body))
            changed += 1
        }
        if next != store.prompts { store.setPrompts(next) }
        summary.promptsChanged += changed
        for prompt in toPush {
            let order = Double(next.firstIndex(of: prompt) ?? next.count)
            creates.append((SyncKey(.prompts, Self.id(prompt.id)), .prompt(Self.syncBody(prompt, order: order))))
        }
    }

    // MARK: Settings

    /// Stages explicit local settings that differ from the last applied baseline and retained
    /// pre-sign-out values. Also unstages any stale queued write when the user reverted a setting
    /// back to its baseline (or when a newer local edit is refused), preventing an obsolete queued
    /// write from overriding the current local selection. Returns the keys whose value was refused.
    private func stageSettingEdits(
        _ settings: [String: SyncValue],
        baseline: [String: SyncValue],
        retained: [String: SyncValue],
        into summary: inout AccountSyncSummary
    ) async throws -> Set<String> {
        guard !syncedSettingKeys.isEmpty else { return [] }
        var refused: Set<String> = []
        for key in syncedSettingKeys.sorted() {
            let syncKey = SyncKey(.settings, key)
            guard let value = settings[key] else {
                try await engine.unstage(syncKey)
                continue
            }
            if value == baseline[key] || (baseline[key] == nil && value == retained[key]) {
                try await engine.unstage(syncKey)
                continue
            }
            if try await !stage(syncKey, .setting(value), into: &summary) {
                try await engine.unstage(syncKey)
                refused.insert(key)
            }
        }
        return refused
    }

    /// Writes the account's settings into the store; returns the changes to push. `agreed` is
    /// what the sync just before learned (`SyncState.agreedSettings`).
    private func mergeSettings(
        _ mirror: [SyncItem],
        agreed: [String: AgreedSetting],
        baseline: [String: SyncValue],
        retained: [String: SyncValue],
        tombstoned: Set<String>,
        dirty: Set<String>,
        refused: Set<String>,
        pending: Set<String>,
        local: [String: SyncValue],
        into summary: inout AccountSyncSummary
    ) -> [(SyncKey, SyncBody?)] {
        guard !syncedSettingKeys.isEmpty else { return [] }
        var changes: [(SyncKey, SyncBody?)] = []
        var remote: [String: SyncValue] = [:]
        for item in mirror where syncedSettingKeys.contains(item.key.id) {
            if case .setting(let value)? = item.body {
                remote[item.key.id] = value
            }
        }
        var nextBaseline = store.syncedSettingsBaseline
        var nextRetained = store.retainedSyncedSettings
        var changed = 0
        for key in syncedSettingKeys.sorted() {
            if refused.contains(key) || pending.contains(key) { continue }
            if dirty.contains(key) {
                // Keep the in-flight local edit untouched, while advancing the baseline to what
                // the account confirmed so reverting back to the old baseline still pushes next.
                if let remoteValue = remote[key] {
                    nextBaseline[key] = remoteValue
                    nextRetained.removeValue(forKey: key)
                } else if baseline[key] != nil {
                    nextBaseline.removeValue(forKey: key)
                }
                continue
            }
            if let remoteValue = remote[key] {
                if let mine = local[key], mine != remoteValue, agreed[key]?.value == remoteValue {
                    // This device's own earlier send, landed late: what is set here since is newer.
                    changes.append((SyncKey(.settings, key), .setting(mine)))
                } else if local[key] != remoteValue {
                    store.setSetting(key, value: remoteValue)
                    changed += 1
                }
                nextBaseline[key] = remoteValue
                nextRetained.removeValue(forKey: key)
            } else if baseline[key] != nil || (retained[key] != nil && tombstoned.contains(key)) {
                // Previously synced setting disappeared on the account (or reconnecting saw an
                // explicit tombstone): clear the stale local value and reset baseline/retained so
                // a later edit can recreate it cleanly.
                if local[key] != nil {
                    store.removeSetting(key)
                    changed += 1
                }
                nextBaseline.removeValue(forKey: key)
                nextRetained.removeValue(forKey: key)
            }
            // If remote is absent and there is no prior baseline or explicit tombstone (e.g., after
            // a pruned tombstone or on a brand-new account), leave local alone without auto-seeding
            // or deleting; any subsequent explicit local edit will push normally.
        }
        store.syncedSettingsBaseline = nextBaseline
        store.retainedSyncedSettings = nextRetained
        summary.settingsChanged += changed
        return changes
    }

    // MARK: Staging

    /// Stages one change (`body` nil: a delete). A change the account would refuse, or one that
    /// looks like it holds a secret, is left out and named in the summary; the rest goes on.
    @discardableResult
    private func stage(_ key: SyncKey, _ body: SyncBody?, baseRev: Int? = nil, authCorrection: Bool = false,
                       into summary: inout AccountSyncSummary) async throws -> Bool {
        do {
            let change = try body.map { try SyncChange.upsert(key, $0, baseRev: baseRev) } ?? (try SyncChange.delete(key))
            try await engine.stage(change, authCorrection: authCorrection)
            return true
        } catch let error as SyncError {
            summary.rejected.append(AccountSyncSummary.describe(key, body: body, error: error))
            return false
        }
    }

    /// Ids whose value differs between the two lists, including ones only in either.
    static func dirty<T: Equatable>(before: [T], now: [T], id: (T) -> UUID) -> Set<UUID> {
        let old = Dictionary(before.map { (id($0), $0) }) { first, _ in first }
        let new = Dictionary(now.map { (id($0), $0) }) { first, _ in first }
        return Set(old.keys).union(new.keys).filter { old[$0] != new[$0] }
    }

    // MARK: Conversions (the allowlisted fields only, DESIGN §5.1)

    nonisolated static func id(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }

    static func nickname(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// A machine as the account stores it: the address split into host and port (22 left out),
    /// no secret. Nil for an address that doesn't parse.
    public static func syncBody(_ machine: LocalMachine, label: String?) -> SyncHost? {
        guard let endpoint = HostEndpoint.parse(machine.address) else { return nil }
        return SyncHost(nickname: nickname(machine.nickname), host: endpoint.host,
                        port: endpoint.port == 22 ? nil : Int(endpoint.port), username: machine.username,
                        authKind: machine.authKind, label: label)
    }

    static func endpoint(_ remote: SyncHost) -> HostEndpoint? {
        let port = remote.port ?? 22
        guard (1...65535).contains(port) else { return nil }
        return HostEndpoint(host: remote.host, port: UInt16(port))
    }

    /// The saved-address form of an account machine: `host`, `host:port`, `[v6]:port`.
    static func address(_ remote: SyncHost) -> String {
        guard let port = remote.port, port != 22 else { return remote.host }
        return remote.host.contains(":") ? "[\(remote.host)]:\(port)" : "\(remote.host):\(port)"
    }

    static func sameFields(_ machine: LocalMachine, _ remote: SyncHost) -> Bool {
        HostEndpoint.parse(machine.address) == endpoint(remote) && machine.username == remote.username
            && (nickname(machine.nickname) ?? "") == (nickname(remote.nickname) ?? "")
            && machine.authKind == (remote.authKind ?? .key)
    }

    static func syncBody(_ prompt: LocalPrompt, order: Double?) -> SyncPrompt {
        let title = prompt.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return SyncPrompt(title: title.isEmpty ? nil : title, text: prompt.text, order: order)
    }

    static func localPrompt(id: UUID, _ body: SyncPrompt) -> LocalPrompt {
        LocalPrompt(id: id, title: body.title ?? "", text: body.text)
    }

    static func sameFields(_ prompt: LocalPrompt, _ remote: SyncPrompt) -> Bool {
        prompt.title.trimmingCharacters(in: .whitespacesAndNewlines) == (remote.title ?? "") && prompt.text == remote.text
    }
}

/// One account sync at a time, and none lost: a sync asked for while one runs makes that run
/// go round once more when it ends, so an edit made during a sync is pushed by the next round
/// rather than folded into the one already under way.
@MainActor
public final class AccountSyncLoop {
    private let body: @MainActor () async -> Void
    private var running: Task<Void, Never>?
    private var again = false
    /// Bumped by `cancel()`, so a cancelled run that ends late doesn't clear a newer one.
    private var generation = 0

    public init(_ body: @escaping @MainActor () async -> Void) {
        self.body = body
    }

    public var isRunning: Bool { running != nil }

    /// Starts a run, or queues one more round of the run in progress.
    public func request() {
        guard running == nil else {
            again = true
            return
        }
        let started = generation
        running = Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                again = false
                await body()
            } while again && !Task.isCancelled && generation == started
            if generation == started { running = nil }
        }
    }

    /// Returns once no run is in progress or queued.
    public func waitUntilIdle() async {
        while let running { await running.value }
    }

    /// Stops after the current round and drops any queued one.
    public func cancel() {
        generation += 1
        running?.cancel()
        running = nil
        again = false
    }
}
