import Foundation

/// What `SyncEngine` keeps between launches: the revision to pull from, this device's copy of
/// the service's items (tombstones included, so an editor's `base_rev` is right), and the
/// changes made here that haven't reached the service yet. Nothing in it is secret.
public struct SyncState: Codable, Equatable, Sendable {
    /// The `rev` of the last pull's last page: the next pull's `since`. 0 means a full pull.
    public var since: Int
    public var items: [SyncItem]
    public var pending: [SyncChange]
    /// The sends of settings, machines and prompts that may still land, oldest first. Nil for
    /// none, and in a state from before this field.
    public var itemSends: [ItemSend]?
    /// What the engine learned about the settings agreed with the account, by key. It goes before
    /// the baseline the app keeps, and `AccountLocalSync` moves it there. Nil as `itemSends`.
    public var agreedSettings: [String: AgreedSetting]?
    /// The machines, by sync id, that a send without an answer turned out to have written, with
    /// the revision it wrote. While the account holds that revision, what this device has, or no
    /// longer has, is the newer value. Nil as `itemSends`.
    public var landedMachines: [String: Int]?
    /// The same for the prompts. Nil as `itemSends`.
    public var landedPrompts: [String: LandedPrompt]?
    /// The local copies refused by the account, until the app has merged the account's
    /// answer. A failed pull or a relaunch must not turn them back into new edits.
    var refusedPrompts: [String: SyncPrompt]?
    var refusedMachines: [String: SyncHost]?
    /// Local metadata only. A quota refusal can leave a restore queued while a pull
    /// changes the underlying item, so its current revision cannot tell us intent.
    var pendingAuthCorrections: Set<SyncKey>?
    /// These refused copies still need merging after a failed pull, but were not user edits.
    var refusedAuthCorrections: Set<String>?
    /// Items edited here while a pull deleted them. Until recreated or removed here, the
    /// tombstone is a base revision for a create, not a deletion still to apply locally.
    var editedAfterRemoval: Set<SyncKey>?
    /// Conflicts already applied locally, but not yet returned in a successful summary.
    var unreportedConflicts: Int?

    mutating func clearAuthCorrection(_ key: SyncKey) {
        pendingAuthCorrections?.remove(key)
        if pendingAuthCorrections?.isEmpty == true { pendingAuthCorrections = nil }
    }

    public init(since: Int = 0, items: [SyncItem] = [], pending: [SyncChange] = []) {
        self.since = since
        self.items = items
        self.pending = pending
    }
}

/// A prompt's copy on the account that a send without an answer turned out to have written.
public struct LandedPrompt: Codable, Equatable, Sendable {
    public let rev: Int
}

/// One send of a setting, machine or prompt, kept from before its request goes out until it is known
/// how it ended. A send without an answer may still land later, so a sync that doesn't show it proves
/// nothing. It ends when a newer revision of the item holds its body, or when a pull is past
/// `notAfter`, after which the service refuses it.
///
/// The service returns no id for a write. While protecting a local edit we count a matching
/// write as ours. Once another device changes the value, prefer its next choice too: even
/// a genuinely delayed send can no longer be distinguished from it choosing the old value.
public struct ItemSend: Codable, Equatable, Sendable {
    public let id: UUID
    public let change: SyncChange
    /// The item's revision here when it was sent, or a newer one seen since that this send
    /// didn't write: its write has a newer one.
    public internal(set) var baseRev: Int
    /// The push's `not_after` in the service's milliseconds, nil when the service told no time.
    public let notAfter: Int?
    /// `SyncState.agreedSettings` of a setting before the send, to put back when it wrote nothing.
    /// Nil when the baseline the app keeps still held; the app keeps it until the push has ended.
    public let agreedBefore: AgreedSetting?

    /// Whether `change` is written down before it goes.
    static func covers(_ change: SyncChange) -> Bool {
        switch change.body {
        case .setting?, .host?, .prompt?: true
        default: false
        }
    }

    /// Whether `item`, the account's copy, can be this send's write.
    func mayHaveWritten(_ item: SyncItem) -> Bool {
        guard item.rev > baseRev, item.body == change.body else { return false }
        return notAfter.map { item.updatedMs <= $0 } ?? true
    }
}

/// The value of a setting last agreed with the account; nil when nothing is agreed, as while a
/// send of it is out: whatever the setting is here then counts as an edit.
public struct AgreedSetting: Codable, Equatable, Sendable {
    public let value: SyncValue?
}

extension SyncState {
    /// Sets or, with nil, removes the entry of `key` in `agreedSettings`.
    mutating func setAgreed(_ key: String, _ setting: AgreedSetting?) {
        var next = agreedSettings ?? [:]
        next[key] = setting
        agreedSettings = next.isEmpty ? nil : next
    }

    /// Takes an answered send out: `rev` is what the account holds its value at, nil when it
    /// wrote nothing, which puts back what was agreed before.
    mutating func end(_ send: ItemSend, writtenAs rev: Int?) {
        var sends = itemSends ?? []
        sends.removeAll { $0.id == send.id }
        itemSends = sends.isEmpty ? nil : sends
        if case .setting(let value)? = send.change.body {
            setAgreed(send.change.key.id, rev == nil ? send.agreedBefore : AgreedSetting(value: value))
        }
    }
}

/// Where `SyncState` lives: a file in the app, memory in tests.
public protocol SyncStateStore: Sendable {
    func loadSyncState() throws -> SyncState?
    func saveSyncState(_ state: SyncState) throws
    /// Deletes the state and the refused sends.
    func deleteSyncState() throws
    /// The ids of sends known to have written nothing whose end couldn't be saved in the state.
    /// Kept in another place than the state, so they are on record when saving that fails.
    func loadRefusedSends() -> [UUID]
    func saveRefusedSends(_ ids: [UUID])
}

public final class InMemorySyncStateStore: SyncStateStore, @unchecked Sendable {
    private let lock = NSLock()
    private var state: SyncState?
    private var refusedSends: [UUID] = []

    public init(state: SyncState? = nil) {
        self.state = state
    }

    public func loadSyncState() throws -> SyncState? {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    public func saveSyncState(_ state: SyncState) throws {
        lock.lock(); defer { lock.unlock() }
        self.state = state
    }

    public func deleteSyncState() throws {
        lock.lock(); defer { lock.unlock() }
        state = nil
        refusedSends = []
    }

    public func loadRefusedSends() -> [UUID] {
        lock.lock(); defer { lock.unlock() }
        return refusedSends
    }

    public func saveRefusedSends(_ ids: [UUID]) {
        lock.lock(); defer { lock.unlock() }
        refusedSends = ids
    }
}

/// What a sync changed on this device, for the app to apply to its own stores.
public struct SyncReport: Equatable, Sendable {
    /// Items whose value here changed: new, or edited on another device.
    public var changed: [SyncItem] = []
    /// Items that are gone: deleted on another device, or dropped by a full pull.
    public var removed: [SyncKey] = []
    /// Edits the service refused because their `baseRev` was stale. The local edit is no longer
    /// queued; the app shows both and stages again with `baseRev: server?.rev ?? 0` to keep its own.
    public var conflicts: [SyncConflict] = []
    /// Changes the service refused as invalid (`400 invalid_item`), dropped from the queue.
    public var rejected: [SyncRejection] = []
    /// The account is at a cap (`403 quota`): the queue stays until something is deleted.
    public var overQuota = false
    /// This sync was a full pull, which replaced this device's copy (DESIGN §5.5).
    public var replaced = false
}

public struct SyncConflict: Equatable, Sendable {
    public let local: SyncChange
    let isAuthCorrection: Bool
    /// The service's copy (perhaps a tombstone), or nil when it holds none.
    public let server: SyncItem?
}

public struct SyncRejection: Equatable, Sendable {
    public let change: SyncChange
    public let field: String
}

/// Sync of non-secret settings with the account service (DESIGN §5).
///
/// - **Order.** The service orders writes: each takes the account's next revision, and the last
///   write to reach it wins, per item. Settings are one item per key, so two devices changing
///   different settings don't clobber each other. Machine and prompt creates, prompt edits
///   and machine auth-kind corrections use `baseRev`. Ordinary machine edits and deletes
///   are unconditional. Edits to queued creates and restores keep their revision guard.
/// - **Push.** `stage` queues a change, which `SyncChange` has already checked against the
///   service's schema and `SyncSecretScan`. `sync` pushes the queue (≤ 100 changes and 256 KB a
///   push), then pulls. A change with `baseRev` that the service refuses comes back in
///   `SyncReport.conflicts` with the service's copy.
/// - **Lost answers.** A push without an answer may have been written, or may still be. Settings,
///   machines and prompts are written down before they go (`ItemSend`), with a time after which the
///   service refuses them, so a landing seen later is known as this device's own and not as
///   another's edit.
/// - **Pull.** `GET /v1/sync?since=<rev>`, then `?cursor=<cursor>` while `more`, sending the
///   cursor back unchanged; the last page's `rev` is the next `since`. Pages are applied only
///   once the last one has arrived, so a pull cut short changes nothing.
/// - **Replace.** A full pull (`since` 0, or after `410 reset_required`) doesn't list the
///   tombstones pruned while it ran, so it replaces this device's copy: every item it doesn't
///   list as live is removed (DESIGN §5.5). Queued local changes are kept and pushed next.
public actor SyncEngine {
    /// The service's push limits (sync.ts `MAX_CHANGES`, `MAX_SYNC_BODY_BYTES`).
    public static let maxChangesPerPush = 100
    public static let maxPushBytes = 256 * 1024
    /// Full pulls tried in a row when the service keeps answering `410 reset_required`.
    static let maxResets = 3
    /// How long after it goes a push with settings, machines or prompts may still be written.
    static let landingMs = 120_000

    private let session: AccountSession
    private let store: SyncStateStore
    private let now: @Sendable () -> Date
    private var state: SyncState
    private var running: (task: Task<SyncReport, Error>, sharesOnly: Bool)?
    /// Bumped by `clear()`. A run started under another epoch belongs to a session that has
    /// ended: after every await it checks this, and drops its results without touching
    /// `state` or the store, so a sign-out mid-sync can't write the old account's copy back.
    private var epoch = 0
    /// Setting keys that require explicit opt-in via `setEnabledOptInSettingKeys` (gated behind a
    /// service `/v1/health` feature flag) so a fresh engine never pushes them before capability
    /// confirmation, even if another sync step (e.g. `AccountShareSync`) runs first.
    private static let optInSettingKeys: Set<String> = Set(SyncVoiceSettingKey.all)
    /// Enabled subset of `optInSettingKeys`; ordinary settings outside `optInSettingKeys` are
    /// always eligible for outbound pushes.
    private var enabledOptInSettingKeys: Set<String> = []
    /// The service's clock in its last answer, and when that arrived.
    private var serviceClock: (nowMs: Int, readAt: ContinuousClock.Instant)?
    /// The settings in the push that is out now.
    private var sending: Set<String> = []

    public init(session: AccountSession, store: SyncStateStore, now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.session = session
        self.store = store
        self.now = now
        var state = try store.loadSyncState() ?? SyncState()
        let refused = store.loadRefusedSends()
        if !refused.isEmpty {
            for send in state.itemSends ?? [] where refused.contains(send.id) { state.end(send, writtenAs: nil) }
            // When this fails too, they stay on record for the next launch.
            if (try? store.saveSyncState(state)) != nil { store.saveRefusedSends([]) }
        }
        self.state = state
    }

    /// The state as kept, for tests and diagnostics.
    public var currentState: SyncState { state }

    /// The live items of `collection` as this device sees them: the service's copy with the
    /// queued local changes applied.
    public func items(in collection: SyncCollection) -> [SyncItem] {
        effective().values.filter { $0.key.collection == collection }.sorted { $0.key.id < $1.key.id }
    }

    /// The item as this device sees it, nil when absent or deleted.
    public func item(_ key: SyncKey) -> SyncItem? { effective()[key] }

    /// The revision of the service's copy (tombstones included), for an editor's `baseRev`.
    /// 0 when the service has never held it.
    public func serverRev(_ key: SyncKey) -> Int {
        state.items.first { $0.key == key }?.rev ?? 0
    }

    /// Queues a local change; a later change to the same item replaces it. The change is
    /// checked here whatever made it (`SyncChange.validate`), so nothing secret-like is queued.
    public func stage(_ change: SyncChange) throws {
        try stage(change, authCorrection: false)
    }

    func stage(_ change: SyncChange, authCorrection: Bool) throws {
        try change.validate()
        state.pending.removeAll { $0.key == change.key }
        state.pending.append(change)
        if authCorrection {
            if state.pendingAuthCorrections == nil { state.pendingAuthCorrections = [] }
            state.pendingAuthCorrections?.insert(change.key)
        } else {
            state.clearAuthCorrection(change.key)
        }
        try store.saveSyncState(state)
    }

    /// A queued user edit cannot overwrite a live copy pulled behind the overlay.
    /// A deletion, however, is the revision to restore against.
    func pendingEditBase(_ key: SyncKey) -> Int? {
        guard state.pendingAuthCorrections?.contains(key) != true,
              let base = state.pending.first(where: { $0.key == key })?.baseRev else { return nil }
        if let item = state.items.first(where: { $0.key == key }), item.deleted { return item.rev }
        return base
    }

    /// Removes any queued local change for `key` (for example, when the user reverted a setting
    /// back to its synced baseline before an earlier queued write could push).
    public func unstage(_ key: SyncKey) throws {
        guard state.pending.contains(where: { $0.key == key }) else { return }
        state.pending.removeAll { $0.key == key }
        state.clearAuthCorrection(key)
        try store.saveSyncState(state)
    }

    /// `SyncState.agreedSettings` without the settings in a push that is still out: a refusal
    /// would put those back.
    public func settledAgreedSettings() -> [String: AgreedSetting] {
        (state.agreedSettings ?? [:]).filter { !sending.contains($0.key) }
    }

    /// The machines whose copy on the account is still the one in `SyncState.landedMachines`.
    public func landedMachines() -> Set<String> {
        Set(currentMachineLandings().keys)
    }

    private func currentMachineLandings() -> [String: Int] {
        (state.landedMachines ?? [:]).filter { serverRev(SyncKey(.hosts, $0.key)) == $0.value }
    }

    /// The prompts whose copy on the account is still the one in `SyncState.landedPrompts`.
    public func landedPrompts() -> [String: LandedPrompt] {
        (state.landedPrompts ?? [:]).filter { serverRev(SyncKey(.prompts, $0.key)) == $0.value.rev }
    }

    /// Retire the rejected text once the app has merged it, but keep the notice if a
    /// later push, pull or share upload fails. Never store the body of an unvalidated edit.
    func recordMerge(refused: [String: SyncPrompt]?, refusedMachines: [String: SyncHost]?,
                     editedAfterRemoval: Set<SyncKey>, conflicts: Int) throws {
        let edits = editedAfterRemoval.isEmpty ? nil : editedAfterRemoval
        let count = conflicts == 0 ? nil : conflicts
        guard refused != nil || refusedMachines != nil || edits != state.editedAfterRemoval
                || count != state.unreportedConflicts else { return }
        if let refusedMachines {
            let left = state.refusedMachines?.filter { refusedMachines[$0.key] != $0.value } ?? [:]
            state.refusedMachines = left.isEmpty ? nil : left
            state.refusedAuthCorrections = state.refusedAuthCorrections?.filter { left[$0] != nil }
            if state.refusedAuthCorrections?.isEmpty == true { state.refusedAuthCorrections = nil }
        }
        if let refused {
            let left = state.refusedPrompts?.filter { refused[$0.key] != $0.value } ?? [:]
            state.refusedPrompts = left.isEmpty ? nil : left
        }
        state.editedAfterRemoval = edits
        state.unreportedConflicts = count
        try store.saveSyncState(state)
    }

    func reportedConflicts(_ count: Int) throws {
        guard state.unreportedConflicts == count else { return }
        var reported = state
        reported.unreportedConflicts = nil
        try store.saveSyncState(reported)
        state = reported
    }

    /// Drops `taken` from `SyncState.agreedSettings`, once the caller has it in its baseline.
    public func forgetAgreedSettings(_ taken: [String: AgreedSetting]) throws {
        let left = state.agreedSettings?.filter { taken[$0.key] != $0.value } ?? [:]
        state.agreedSettings = left.isEmpty ? nil : left
        try store.saveSyncState(state)
    }

    /// Forgets everything: at sign-out and account deletion. The app's own copies stay. A sync
    /// in flight is cancelled and whatever it still receives is dropped; the next sync is a
    /// full pull from 0.
    public func clear() throws {
        epoch += 1
        running?.task.cancel()
        running = nil
        state = SyncState()
        try store.deleteSyncState()
    }

    /// Configures which opt-in `.settings` keys outbound pushes may send (applies to every
    /// `sync()` call on this engine, including share syncs). Ordinary settings stay unaffected.
    public func setEnabledOptInSettingKeys(_ keys: Set<String>) {
        enabledOptInSettingKeys = keys
    }

    /// Pushes the queue, then pulls. Concurrent calls share one run. A run that `clear()`
    /// ended throws `CancellationError`.
    public func sync() async throws -> SyncReport {
        try await sync(sharesOnly: false)
    }

    /// The app has already merged its local stores. A share upload must not pull the other
    /// collections past that merge, or send edits that the app has not reconciled yet.
    func pushShares() async throws -> SyncReport {
        try await sync(sharesOnly: true)
    }

    private func sync(sharesOnly: Bool) async throws -> SyncReport {
        let started = epoch
        while let active = running {
            let report = try await active.task.value
            try ensureCurrent(started)
            if active.sharesOnly == sharesOnly { return report }
            if running?.task == active.task { running = nil }
        }
        let task = Task { try await self.run(epoch: started, sharesOnly: sharesOnly) }
        running = (task, sharesOnly)
        defer { if running?.task == task { running = nil } }
        return try await task.value
    }

    /// Throws when `clear()` ran since `started`: the caller must not apply or save anything.
    private func ensureCurrent(_ started: Int) throws {
        guard epoch == started else { throw CancellationError() }
    }

    private func run(epoch started: Int, sharesOnly: Bool) async throws -> SyncReport {
        try ensureCurrent(started)
        var report = SyncReport()
        if sharesOnly {
            try await push(into: &report, epoch: started, sharesOnly: true)
            try ensureCurrent(started)
            try store.saveSyncState(state)
            return report
        }
        let before = effective()
        try await push(into: &report, epoch: started, sharesOnly: false)
        try await pull(into: &report, epoch: started)
        try ensureCurrent(started)
        try store.saveSyncState(state)
        let after = effective()
        for (key, item) in after where before[key]?.body != item.body {
            report.changed.append(item)
        }
        report.changed.sort { $0.key.description < $1.key.description }
        report.removed = before.keys.filter { after[$0] == nil }.sorted { $0.description < $1.description }
        return report
    }

    // MARK: Push

    private func push(into report: inout SyncReport, epoch started: Int, sharesOnly: Bool) async throws {
        // The queue boundary: a change from a stored state was never checked by `stage`.
        var eligible: [SyncChange] = []
        for change in state.pending {
            if sharesOnly && change.key.collection != .shares { continue }
            if change.key.collection == .settings,
               Self.optInSettingKeys.contains(change.key.id),
               !enabledOptInSettingKeys.contains(change.key.id) {
                continue
            }
            do {
                try change.validate()
                eligible.append(change)
            } catch {
                report.rejected.append(SyncRejection(change: change, field: Self.field(of: error)))
                dropPending(change)
            }
        }
        // Capture intent with the batch, before another stage can replace a queued change.
        let corrections = state.pendingAuthCorrections
        if serviceClock == nil, eligible.contains(where: ItemSend.covers) {
            // Only the clock is needed for `not_after`. Journaling a newer mirror before
            // the app can merge it would turn unchanged local copies into edits on retry.
            let page: SyncPage
            do {
                page = try await firstPage(since: state.since)
            } catch AccountError.refused(410, "reset_required", _, _, _) {
                try ensureCurrent(started)
                page = try await firstPage(since: 0)
            }
            try ensureCurrent(started)
            read(clock: page.nowMs)
        }
        var queue = eligible
        while !queue.isEmpty {
            let batch = try Self.nextBatch(of: queue)
            queue.removeFirst(batch.count)
            var remaining = batch
            while !remaining.isEmpty {
                let changes = remaining
                do {
                    let result = try await send(changes, epoch: started)
                    remaining = try apply(result, of: changes, corrections: corrections, into: &report)
                } catch AccountError.refused(400, "invalid_item", let field, let index?, _) where changes.indices.contains(index) {
                    try ensureCurrent(started)
                    // One bad change refuses the whole push: drop it, push the rest again.
                    let bad = changes[index]
                    report.rejected.append(SyncRejection(change: bad, field: field ?? ""))
                    dropPending(bad)
                    remaining.remove(at: index)
                } catch AccountError.refused(403, "quota", _, _, _) {
                    try ensureCurrent(started)
                    report.overQuota = true
                    return
                }
            }
            try store.saveSyncState(state)
        }
    }

    /// Pushes `changes` in one request. Its settings, machines and prompts are saved as sent, and
    /// the settings as not agreed, before it goes, so that holds however the request or the app ends.
    /// A request that provably wrote nothing takes exactly that back; one without an answer
    /// leaves it.
    private func send(_ changes: [SyncChange], epoch started: Int) async throws -> SyncPushResult {
        let covered = changes.filter(ItemSend.covers)
        let notAfter = covered.isEmpty ? nil : serviceClock.map {
            $0.nowMs + Int($0.readAt.duration(to: .now) / Duration.milliseconds(1)) + Self.landingMs
        }
        let sends = covered.map {
            ItemSend(id: UUID(), change: $0, baseRev: serverRev($0.key), notAfter: notAfter,
                     agreedBefore: $0.key.collection == .settings ? state.agreedSettings?[$0.key.id] : nil)
        }
        defer { sending = [] }
        if !sends.isEmpty {
            var journaled = state
            journaled.itemSends = (state.itemSends ?? []) + sends
            for send in sends where send.change.key.collection == .settings {
                sending.insert(send.change.key.id)
                journaled.setAgreed(send.change.key.id, AgreedSetting(value: nil))
            }
            try store.saveSyncState(journaled)
            state = journaled
        }
        let client = session.client
        do {
            let result = try await session.authorized {
                try await client.push(changes, notAfter: notAfter, accessToken: $0)
            }
            try ensureCurrent(started)
            read(clock: result.nowMs)
            for send in sends {
                let applied = result.applied.first { $0.key == send.change.key }
                state.end(send, writtenAs: applied?.rev)
            }
            return result
        } catch let unanswered as SyncPushUnanswered {
            try ensureCurrent(started)
            throw unanswered.reason
        } catch {
            try ensureCurrent(started)
            if !sends.isEmpty {
                for send in sends { state.end(send, writtenAs: nil) }
                do {
                    try store.saveSyncState(state)
                } catch {
                    // The saved state still has them out; the next launch takes them back.
                    store.saveRefusedSends(store.loadRefusedSends() + sends.map(\.id))
                }
            }
            throw error
        }
    }

    private static func field(of error: Error) -> String {
        switch error as? SyncError {
        case .invalid(let field)?, .secretLike(let field)?: return field
        case .tooLarge?, nil: return "body"
        }
    }

    /// The longest prefix of `queue` within one push's limits.
    static func nextBatch(of queue: [SyncChange]) throws -> [SyncChange] {
        let encoder = JSONEncoder()
        var batch: [SyncChange] = []
        var bytes = 16
        for change in queue.prefix(maxChangesPerPush) {
            let size = try encoder.encode(change).count + 1
            if !batch.isEmpty && bytes + size > maxPushBytes { break }
            batch.append(change)
            bytes += size
        }
        return batch
    }

    private func apply(_ result: SyncPushResult, of changes: [SyncChange], corrections: Set<SyncKey>?,
                       into report: inout SyncReport) throws -> [SyncChange] {
        var retry: [SyncChange] = []
        let updatedMs = Int(now().timeIntervalSince1970 * 1000)
        for applied in result.applied {
            guard let change = changes.first(where: { $0.key == applied.key }) else { continue }
            // Include acknowledged deletes, even though only upserts are journaled.
            // A delayed send could still overwrite this device's own newer edit.
            if let indices = state.itemSends?.indices {
                for index in indices where state.itemSends?[index].change.key == applied.key {
                    if let base = state.itemSends?[index].baseRev, base < applied.rev {
                        state.itemSends?[index].baseRev = applied.rev
                    }
                }
            }
            if applied.rev == 0 {
                state.items.removeAll { $0.key == applied.key }
            } else {
                store(SyncItem(key: applied.key, rev: applied.rev, updatedMs: updatedMs, body: change.body), force: false)
            }
            state.editedAfterRemoval?.remove(change.key)
            dropPending(change)
        }
        for conflict in result.conflicts {
            guard let change = changes.first(where: { $0.key == conflict.key }) else { continue }
            let isCorrection = corrections?.contains(change.key) == true
            if let server = conflict.server {
                let restore = server.deleted && !isCorrection && editedAfterUnansweredSend(change)
                store(server, force: true)
                if restore {
                    if state.editedAfterRemoval == nil { state.editedAfterRemoval = [] }
                    state.editedAfterRemoval?.insert(change.key)
                    dropPending(change)
                    continue
                }
            } else {
                state.items.removeAll { $0.key == conflict.key }
                // A pruned tombstone has no revision. Retry this restore once as a
                // create, never as an unconditional write over a concurrent recreation.
                if state.editedAfterRemoval?.contains(change.key) == true,
                   let base = change.baseRev, base > 0, let body = change.body,
                   let index = state.pending.firstIndex(of: change) {
                    let create = try SyncChange.upsert(change.key, body, baseRev: 0)
                    state.pending[index] = create
                    retry.append(create)
                    continue
                }
            }
            state.editedAfterRemoval?.remove(change.key)
            dropPending(change)
            // If an earlier unanswered push landed first, the pull settles that
            // send. It isn't a competing edit.
            if let server = conflict.server, state.itemSends?.contains(where: {
                $0.change.key == change.key && $0.mayHaveWritten(server)
            }) == true { continue }
            if case .host(let host)? = change.body {
                if state.refusedMachines == nil { state.refusedMachines = [:] }
                state.refusedMachines?[change.key.id] = host
                if isCorrection {
                    if state.refusedAuthCorrections == nil { state.refusedAuthCorrections = [] }
                    state.refusedAuthCorrections?.insert(change.key.id)
                } else {
                    state.refusedAuthCorrections?.remove(change.key.id)
                }
            } else if case .prompt(let prompt)? = change.body {
                if state.refusedPrompts == nil { state.refusedPrompts = [:] }
                state.refusedPrompts?[change.key.id] = prompt
            }
            report.conflicts.append(SyncConflict(local: change, isAuthCorrection: isCorrection, server: conflict.server))
        }
        if state.editedAfterRemoval?.isEmpty == true { state.editedAfterRemoval = nil }
        return retry
    }

    /// A later edit can outlive a deletion whether the unanswered upload is still
    /// in the journal or a pull has already confirmed its exact revision.
    private func editedAfterUnansweredSend(_ change: SyncChange) -> Bool {
        guard let base = change.baseRev, let body = change.body else { return false }
        let landed: Int?
        switch change.key.collection {
        case .hosts: landed = state.landedMachines?[change.key.id]
        case .prompts: landed = state.landedPrompts?[change.key.id]?.rev
        default: return false
        }
        if let item = state.items.first(where: { $0.key == change.key && !$0.deleted }) {
            return landed == base && item.rev == base && item.body != body
        }
        return state.itemSends?.contains {
            $0.change.key == change.key && $0.change.baseRev == base && $0.change.body != body
        } == true
    }

    /// Unqueues `change`, unless it was replaced by a newer edit while its push ran.
    private func dropPending(_ change: SyncChange) {
        guard let index = state.pending.firstIndex(of: change) else { return }
        state.pending.remove(at: index)
        state.clearAuthCorrection(change.key)
    }

    // MARK: Pull

    private func read(clock nowMs: Int?) {
        serviceClock = nowMs.map { ($0, .now) }
    }

    /// A quota refusal can leave the upload queued when the pull sees its
    /// landing or its deletion. Only a later edit may restore a deleted item.
    private func settlePending(_ sent: SyncChange, against item: SyncItem) throws {
        guard let index = state.pending.firstIndex(where: { $0.key == sent.key }) else { return }
        let queued = state.pending[index]
        if queued == sent {
            guard !item.deleted else { return }
            state.pending.remove(at: index)
            state.clearAuthCorrection(sent.key)
        } else if let base = queued.baseRev, base == sent.baseRev, let body = queued.body {
            state.pending[index] = try .upsert(queued.key, body, baseRev: item.rev)
        }
    }

    /// Ends the sends that the account's copy, complete up to `nowMs`, decides.
    private func settleSends(asOf nowMs: Int?) throws {
        // Pulls without outstanding sends can also supersede or delete a landed item.
        defer {
            if state.landedMachines != nil {
                let current = currentMachineLandings()
                state.landedMachines = current.isEmpty ? nil : current
            }
            if state.landedPrompts != nil {
                let current = landedPrompts()
                state.landedPrompts = current.isEmpty ? nil : current
            }
        }
        guard var sends = state.itemSends else { return }
        for key in Set(sends.map(\.change.key)) {
            guard let item = state.items.first(where: { $0.key == key }) else { continue }
            // One send wrote it. Of several that fit, the one that can land longest stays.
            let fitting = sends.indices.filter { sends[$0].change.key == key && sends[$0].mayHaveWritten(item) }
            if let landed = fitting.min(by: { sends[$0].notAfter ?? .max < sends[$1].notAfter ?? .max }) {
                switch item.body {
                case .setting(let value)?:
                    state.setAgreed(key.id, AgreedSetting(value: value))
                case .prompt?:
                    try settlePending(sends[landed].change, against: item)
                    if state.landedPrompts == nil { state.landedPrompts = [:] }
                    state.landedPrompts?[key.id] = LandedPrompt(rev: item.rev)
                default:
                    try settlePending(sends[landed].change, against: item)
                    state.landedMachines = (state.landedMachines ?? [:]).merging([key.id: item.rev]) { $1 }
                }
                sends.remove(at: landed)
            } else {
                // A quota-blocked edit can predate the pull that saw the deletion.
                // Keep its guard before retiring the unanswered send.
                if item.deleted, key.collection == .hosts || key.collection == .prompts,
                   state.pendingAuthCorrections?.contains(key) != true {
                    for send in sends where send.change.key == key && send.baseRev < item.rev {
                        try settlePending(send.change, against: item)
                    }
                }
                // Acknowledgements advanced baseRev in apply(). A newer, different
                // revision came from elsewhere: don't push that adopted value back.
                sends.removeAll { $0.change.key == key && $0.baseRev < item.rev }
            }
            for index in sends.indices where sends[index].change.key == key {
                sends[index].baseRev = max(sends[index].baseRev, item.rev)
            }
        }
        if let nowMs {
            sends.removeAll { send in send.notAfter.map { nowMs > $0 } ?? false }
        }
        state.itemSends = sends.isEmpty ? nil : sends
    }

    private func pull(into report: inout SyncReport, epoch started: Int) async throws {
        var resets = 0
        var since = state.since
        while true {
            do {
                let (items, rev, nowMs) = try await pullPages(since: since)
                try ensureCurrent(started)
                if since == 0 {
                    // A full pull replaces this device's copy (DESIGN §5.5): what it doesn't
                    // list is gone, including deletes whose tombstones were pruned meanwhile.
                    state.items = []
                    report.replaced = true
                }
                for item in items { store(item, force: false) }
                state.since = rev
                try settleSends(asOf: nowMs)
                return
            } catch AccountError.refused(410, "reset_required", _, _, _) where resets < Self.maxResets {
                try ensureCurrent(started)
                resets += 1
                since = 0
            }
        }
    }

    private func firstPage(since: Int) async throws -> SyncPage {
        let client = session.client
        return try await session.authorized { try await client.pull(since: since, accessToken: $0) }
    }

    /// Every page from `since`, the revision to pull from next time, and the service's clock at
    /// the first page: the pages hold every write up to then.
    private func pullPages(since: Int) async throws -> ([SyncItem], Int, nowMs: Int?) {
        let client = session.client
        var page = try await firstPage(since: since)
        read(clock: page.nowMs)
        let nowMs = page.nowMs
        var items = page.changes
        while page.more {
            guard let cursor = page.cursor else { throw AccountError.malformedResponse }
            page = try await session.authorized { try await client.pull(cursor: cursor, accessToken: $0) }
            items += page.changes
        }
        return (items, page.rev, nowMs)
    }

    // MARK: The local copy

    /// Keeps `item` unless a newer revision of it is already here (`force`: the service's copy
    /// from a conflict, which is current by definition).
    private func store(_ item: SyncItem, force: Bool) {
        if let index = state.items.firstIndex(where: { $0.key == item.key }) {
            if force || item.rev >= state.items[index].rev { state.items[index] = item }
        } else {
            state.items.append(item)
        }
    }

    /// The service's copy, live items only, with the queue applied over it.
    private func effective() -> [SyncKey: SyncItem] {
        var view: [SyncKey: SyncItem] = [:]
        for item in state.items where !item.deleted { view[item.key] = item }
        for change in state.pending {
            if let body = change.body {
                let base = view[change.key] ?? state.items.first { $0.key == change.key }
                view[change.key] = SyncItem(key: change.key, rev: base?.rev ?? 0, updatedMs: base?.updatedMs ?? 0, body: body)
            } else {
                view[change.key] = nil
            }
        }
        return view
    }
}
