import Foundation

/// What the app last showed for each machine, on disk, so a cold start paints it before
/// the network answers and refreshes behind it (slow-network fix 4).
///
/// Four things are kept: the agent list (per machine and herdr session), the newest chat
/// page per agent, the Gram inbox's first page, and the text of each terminal's last
/// screen. The first three are kept as the exact JSON line herdr answered, recorded by
/// `HerdrClient` and decoded by the same decoders a live reply goes through, so a cached
/// screen and a fresh one cannot disagree about what a field means. The terminal is plain
/// text, no escape sequences.
///
/// - **Where.** The app passes its Caches directory: never backed up or synced, and iOS
///   may purge it under storage pressure, which is fine for content that is only a head
///   start.
/// - **Keyed by** owner (a saved machine `user@host:port`, or a guest share) and, for a
///   machine, the herdr session.
/// - **Bounded.** `budgetBytes` (20 MB) over all owners, least recently used first out.
///   A file's modification date is its last use, so the order survives a relaunch. One
///   entry over `entryLimitBytes` is not kept, so a single huge reply cannot flush the rest.
/// - **Content, not credentials.** The app's own credentials, keys and tokens never pass
///   through here. The cached replies and screen text are whatever the agents printed,
///   which can include secrets of their own; they get the same protection as the app's
///   other files (sandbox, iOS Data Protection, no backup) and nothing more. Forgetting a
///   machine or leaving a share wipes its entries.
///
/// Thread-safe: every file operation runs on one serial queue. Writes are asynchronous
/// (the caller never waits on disk to show a fresh reply); reads wait for the writes
/// queued before them, so a read always sees the newest record.
public final class ContentCache: @unchecked Sendable {
    public static let defaultBudgetBytes = 20 << 20
    public static let defaultEntryLimitBytes = 2 << 20

    /// Whose content a directory holds. Wiping an owner removes every session under it.
    public enum Owner: Hashable, Sendable {
        /// A saved machine, keyed `user@host:port` (`SessionChoice.machineKey` in the app).
        case machine(String)
        /// A guest share (`GuestAccess.id`).
        case share(String)

        var directoryName: String {
            switch self {
            case .machine(let key): return "m-" + ContentCache.fileSafe(key)
            case .share(let id): return "g-" + ContentCache.fileSafe(id)
            }
        }
    }

    public let root: URL
    public let budgetBytes: Int
    public let entryLimitBytes: Int

    private let queue = DispatchQueue(label: "herdr.content-cache")
    private let files = FileManager.default
    /// Relative path → size and last use. Built from disk on first use, then kept in step.
    private var index: [String: (bytes: Int, used: Date)]?
    private let now: @Sendable () -> Date

    /// Which wipe a scope was made after. A scope writes only while its owner has not been
    /// wiped since (nor the whole cache): leaving a share pops screens whose teardown still
    /// keeps the terminal's last screen, and a reply in flight on a forgotten machine's
    /// client still lands. Without this, either put the wiped content straight back.
    /// Making a scope again (re-pairing, re-joining) takes a fresh lease, so it keeps again.
    struct Lease: Equatable, Sendable {
        let ownerWipes: Int
        let allWipes: Int
    }
    /// Wipes per owner and of everything, in memory; read and changed on `queue` only.
    private var ownerWipes: [Owner: Int] = [:]
    private var allWipes = 0
    /// Per path, when the request behind the copy kept there was sent, for the entries whose
    /// writes say (the agent list). In memory, on `queue` only, like the wipes.
    private var keptSentAt: [String: ContinuousClock.Instant] = [:]

    public init(root: URL, budgetBytes: Int = ContentCache.defaultBudgetBytes,
                entryLimitBytes: Int = ContentCache.defaultEntryLimitBytes,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root
        self.budgetBytes = budgetBytes
        self.entryLimitBytes = entryLimitBytes
        self.now = now
    }

    /// The handle a client (and the views reading through it) uses for one machine's
    /// session, or one guest share. A share's `sharedTarget` and `sharedName` name the one
    /// agent it shows (as `GuestAccess.agentTarget` and `agentName`).
    public func scope(machine: String, session: String?) -> ContentCacheScope {
        let owner = Owner.machine(machine)
        return ContentCacheScope(cache: self, owner: owner, session: session, sharedAgent: nil,
                                 lease: lease(for: owner))
    }

    public func scope(share id: String, sharedTarget: String, sharedName: String? = nil) -> ContentCacheScope {
        let owner = Owner.share(id)
        return ContentCacheScope(cache: self, owner: owner, session: nil,
                                 sharedAgent: ContentCacheScope.SharedAgentFilter(target: sharedTarget, name: sharedName),
                                 lease: lease(for: owner))
    }

    /// Cache scope for a dynamic folder share: caches the host's folder-scoped agent list and
    /// each live member's chat/terminal, while still prohibiting owner-only Gram head storage.
    public func scope(folderShare id: String) -> ContentCacheScope {
        let owner = Owner.share(id)
        return ContentCacheScope(cache: self, owner: owner, session: nil,
                                 sharedAgent: nil,
                                 lease: lease(for: owner))
    }

    private func lease(for owner: Owner) -> Lease {
        queue.sync { currentLease(owner) }
    }

    private func currentLease(_ owner: Owner) -> Lease {
        Lease(ownerWipes: ownerWipes[owner] ?? 0, allWipes: allWipes)
    }

    // MARK: Storage

    /// Keeps `data` at `path` for `owner`, unless `owner` was wiped after `lease` was taken.
    /// Checked on the queue, in order with the wipes, so a write queued before a wipe is
    /// removed by it and one after it is dropped. A value over `entryLimitBytes` is not
    /// kept and drops the older copy, under the same lease: a stale scope must not remove
    /// what a newer one kept either.
    ///
    /// `sentAt`, when the request `data` answers was sent: a reply to a request sent before
    /// the one already written at `path` is dropped. Checked here, at the entry, because
    /// every client for one machine and session writes the same entry, and a replaced client
    /// (a session switch away and back) can still be answering an older request.
    func write(_ data: Data, to path: String, owner: Owner, lease: Lease, sentAt: ContinuousClock.Instant? = nil) {
        queue.async {
            guard self.currentLease(owner) == lease else { return }
            if let sentAt {
                guard self.keptSentAt[path].map({ $0 <= sentAt }) ?? true else { return }
                self.keptSentAt[path] = sentAt
            }
            // Too big to keep: drop any older copy too, so a stale screen cannot outlive it.
            guard data.count <= self.entryLimitBytes else {
                self.removeEntry(path)
                return
            }
            var index = self.loadIndex()
            let url = self.root.appendingPathComponent(path)
            let used = self.now()
            do {
                try self.files.createDirectory(at: url.deletingLastPathComponent(),
                                               withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                // Same clock as a read stamps, so the order on disk is the order of use.
                try? self.files.setAttributes([.modificationDate: used], ofItemAtPath: url.path)
            } catch {
                return
            }
            index[path] = (data.count, used)
            self.index = index
            self.evict(keeping: path)
        }
    }

    /// Removes `path` for `owner`, under the same lease as `write`.
    func remove(_ path: String, owner: Owner, lease: Lease) {
        queue.async {
            guard self.currentLease(owner) == lease else { return }
            self.removeEntry(path)
        }
    }

    func read(_ path: String) -> Data? {
        queue.sync {
            var index = loadIndex()
            guard index[path] != nil else { return nil }
            let url = root.appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url) else {
                index[path] = nil
                self.index = index
                return nil
            }
            let used = now()
            index[path] = (data.count, used)
            self.index = index
            // The modification date is the persisted "last used", so LRU order survives a relaunch.
            try? files.setAttributes([.modificationDate: used], ofItemAtPath: url.path)
            return data
        }
    }

    func contains(_ path: String) -> Bool {
        queue.sync { loadIndex()[path] != nil }
    }

    /// Removes everything kept for `owner`: a forgotten machine, a share the guest left.
    public func wipe(_ owner: Owner) {
        queue.sync {
            let prefix = owner.directoryName + "/"
            ownerWipes[owner, default: 0] += 1   // every scope made before this stops writing
            for key in keptSentAt.keys where key.hasPrefix(prefix) { keptSentAt[key] = nil }
            try? files.removeItem(at: root.appendingPathComponent(owner.directoryName))
            if var index {
                for key in index.keys where key.hasPrefix(prefix) { index[key] = nil }
                self.index = index
            }
        }
    }

    /// Removes everything.
    public func wipeAll() {
        queue.sync {
            allWipes += 1
            try? files.removeItem(at: root)
            index = [:]
            keptSentAt = [:]
        }
    }

    /// Bytes currently kept. Waits for queued writes.
    public var totalBytes: Int {
        queue.sync { loadIndex().values.reduce(0) { $0 + $1.bytes } }
    }

    /// Returns once every write queued so far is on disk (another process, or another
    /// instance over the same directory, then sees it).
    public func flush() {
        queue.sync {}
    }

    private func removeEntry(_ path: String) {
        var index = loadIndex()
        guard index[path] != nil else { return }
        try? files.removeItem(at: root.appendingPathComponent(path))
        index[path] = nil
        self.index = index
    }

    /// Drops the least recently used entries until the total fits the budget. Never the
    /// entry just written: it is what the screen shows now.
    private func evict(keeping fresh: String) {
        guard var index else { return }
        var total = index.values.reduce(0) { $0 + $1.bytes }
        guard total > budgetBytes else { return }
        let oldestFirst = index.filter { $0.key != fresh }.sorted { $0.value.used < $1.value.used }
        for (path, entry) in oldestFirst where total > budgetBytes {
            try? files.removeItem(at: root.appendingPathComponent(path))
            index[path] = nil
            total -= entry.bytes
        }
        self.index = index
    }

    private func loadIndex() -> [String: (bytes: Int, used: Date)] {
        if let index { return index }
        var built: [String: (bytes: Int, used: Date)] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        // Symlinks resolved on both sides (iOS's /var is /private/var), so the relative
        // path is the one `write` used.
        let base = root.resolvingSymlinksInPath().path
        if let walk = files.enumerator(at: root, includingPropertiesForKeys: keys) {
            for case let url as URL in walk {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                let full = url.resolvingSymlinksInPath().path
                guard full.hasPrefix(base + "/") else { continue }
                // Anything in the tree counts, including a temporary file an interrupted
                // atomic write left behind, so it ages out like any entry.
                let relative = String(full.dropFirst(base.count + 1))
                built[relative] = (values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
            }
        }
        index = built
        return built
    }

    /// A path component for any key: URL-safe base64, or a hash when that would be too
    /// long for one file name. Reversibility is not needed, stability is.
    static func fileSafe(_ key: String) -> String {
        let encoded = Data(key.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        guard encoded.count > 120 else { return encoded }
        // FNV-1a, 64-bit: stable across launches and platforms (unlike `Hasher`).
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return "h" + String(hash, radix: 16) + "-" + String(key.utf8.count)
    }
}

/// One machine's herdr session (or one guest share) inside a `ContentCache`. Handed to
/// `HerdrClient`, which records the replies a cold start paints from; the views read the
/// same values back through `client.contentCache`.
public struct ContentCacheScope: Sendable {
    final class SharedAgentFilter: @unchecked Sendable {
        private let lock = NSLock()
        private var target: String
        private var name: String?

        init(target: String, name: String?) {
            self.target = target
            self.name = name
        }

        func snapshot() -> (target: String, name: String?) {
            lock.withLock { (target, name) }
        }

        func update(target: String, name: String?) {
            lock.withLock {
                self.target = target
                if let name { self.name = name }
            }
        }
    }

    public let cache: ContentCache
    public let owner: ContentCache.Owner
    /// The herdr session; nil is the default session. Always nil for a share.
    public let session: String?
    /// For a guest share: the one agent the share shows. Nothing about any other agent is
    /// kept, even when the host's reply carries it. Shared across copies so a live target
    /// rebind updates the scope already held by `HerdrClient`.
    let sharedAgent: SharedAgentFilter?
    /// Taken when the scope was made; a wipe of `owner` after that ends this scope's writes.
    let lease: ContentCache.Lease

    /// For a guest share: the one agent target the share shows.
    public var sharedTarget: String? { sharedAgent?.snapshot().target }
    /// The shared agent's name, for a host whose list omits its ids (as the guest home
    /// matches it).
    public var sharedName: String? { sharedAgent?.snapshot().name }

    /// Updates the agent target (and optional name) this share scope filters and caches for
    /// after a host rebind or rename. No-op on a machine scope or when `target` is invalid.
    public func updateSharedAgent(target: String, name: String? = nil) {
        guard let sharedAgent, let validTarget = GuestAgentBinding.validTarget(target) else { return }
        sharedAgent.update(target: validTarget, name: name.flatMap(GuestAgentBinding.validName))
    }

    private func put(_ data: Data, at path: String, sentAt: ContinuousClock.Instant? = nil) {
        cache.write(data, to: path, owner: owner, lease: lease, sentAt: sentAt)
    }

    private var directory: String {
        switch owner {
        case .machine:
            let name = (session?.isEmpty == false && session != "default") ? session! : "default"
            return owner.directoryName + "/s-" + ContentCache.fileSafe(name)
        case .share:
            return owner.directoryName
        }
    }

    private var agentsPath: String { directory + "/agents.json" }
    private var gramPath: String { directory + "/gram.json" }
    /// One page per agent, and one per subagent or gitmoot review of it (their read-only sheets).
    private func transcriptPath(target: String, subagent: String?, review: String?) -> String {
        let key: String
        if let review {
            key = target + "\u{1F}review\u{1F}" + review
        } else if let subagent {
            key = target + "\u{1F}" + subagent
        } else {
            key = target
        }
        return directory + "/chat-" + ContentCache.fileSafe(key) + ".json"
    }
    private func terminalPath(pane: String) -> String {
        directory + "/term-" + ContentCache.fileSafe(pane) + ".txt"
    }

    private func shows(_ target: String) -> Bool { sharedAgent.map { $0.snapshot().target == target } ?? true }

    // MARK: Reads (the cold-start paint)

    /// The last `agent.list` answer, or nil when none is kept (or it no longer decodes).
    public func agents() -> AgentListing? {
        guard let data = cache.read(agentsPath),
              let result = try? JSONDecoder().decode(ResultEnvelope<AgentListResult>.self, from: data).result
        else { return nil }
        return AgentListing(agents: result.agents, originCapabilities: result.originCapabilities,
                            originMachineID: result.originMachineID, folder: result.folder)
    }

    /// Whether an agent list is kept, without reading it.
    public func hasAgents() -> Bool { cache.contains(agentsPath) }

    /// The newest chat page last fetched for `target`. A review's kept page that names another
    /// session (kept by a build that cached a daemon's fallback to the agent's own
    /// conversation) is a miss: it is never painted as the review's.
    public func transcript(target: String, subagent: String? = nil, review: String? = nil) -> AgentTranscriptPage? {
        guard shows(target),
              let data = cache.read(transcriptPath(target: target, subagent: subagent, review: review)),
              let page = try? JSONDecoder().decode(ResultEnvelope<AgentTranscriptPage>.self, from: data).result
        else { return nil }
        if let review, page.sessionID != review { return nil }
        return page
    }

    /// Whether a chat page is kept for `target`, without reading it.
    public func hasTranscript(target: String) -> Bool {
        shows(target) && cache.contains(transcriptPath(target: target, subagent: nil, review: nil))
    }

    /// The Gram inbox's last first page. Never for a guest: a share has no owner inbox.
    public func gramHead() -> GramListAnswer? {
        guard case .machine = owner, let data = cache.read(gramPath),
              let result = try? JSONDecoder().decode(ResultEnvelope<GramListResult>.self, from: data).result,
              result.messages != nil
        else { return nil }
        return GramListAnswer(messages: result.messages, digest: result.digest, storeID: result.storeID,
                              hasMore: result.hasMore, unreadCount: result.unreadCount)
    }

    /// The text of `pane`'s last screen, one line per row.
    public func terminalText(pane: String) -> String? {
        guard shows(pane), let data = cache.read(terminalPath(pane: pane)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Writes

    public func storeTerminalText(_ text: String, pane: String) {
        guard shows(pane) else { return }
        put(Data(text.utf8), at: terminalPath(pane: pane))
    }

    /// Keeps a terminal's live screen, `rows` top first (SwiftTerm's `liveScreenRows()`),
    /// as `pane`'s last screen, trailing blank rows dropped. A blank screen is kept too, as
    /// "": after an erase, the screen before it must not be what the pane reopens on (a
    /// mount draws nothing for an empty kept screen).
    public func storeTerminalScreen(rows: [String], pane: String) {
        var rows = rows[...]
        while rows.last?.isEmpty == true { rows.removeLast() }
        storeTerminalText(rows.joined(separator: "\n"), pane: pane)
    }

    /// Writes `responseLine` as the kept agent list and waits for it to land: the app's
    /// DEBUG cold-start mock seeds "last launch" with it, and the bench seeds its cached run.
    /// Same path a real reply takes.
    public func seedAgentList(_ responseLine: String) {
        recordAgentList(responseLine, sentAt: .now)
        cache.flush()
    }

    /// `responseLine` is herdr's whole `agent.list` reply, to a request sent at `sentAt`.
    /// Kept unless a reply to a newer request already was, from any client of this machine
    /// and session. For a guest, only the shared agent's row is kept.
    func recordAgentList(_ responseLine: String, sentAt: ContinuousClock.Instant) {
        guard let filter = sharedAgent?.snapshot() else {
            put(Data(responseLine.utf8), at: agentsPath, sentAt: sentAt)
            return
        }
        guard let filtered = Self.keepingOnlyAgent(filter.target, named: filter.name, in: responseLine) else { return }
        put(filtered, at: agentsPath, sentAt: sentAt)
    }

    func recordTranscript(_ responseLine: String, target: String, subagent: String?, review: String?) {
        guard shows(target) else { return }
        put(Data(responseLine.utf8), at: transcriptPath(target: target, subagent: subagent, review: review))
    }

    func recordGramHead(_ responseLine: String) {
        guard case .machine = owner else { return }
        put(Data(responseLine.utf8), at: gramPath)
    }

    /// Drops the kept inbox head: a message on it was deleted (`HerdrClient.gramDelete`).
    func forgetGramHead() {
        cache.remove(gramPath, owner: owner, lease: lease)
    }

    /// The reply with every agent but the shared one removed. Uses the single shared-agent
    /// matching selector (`GuestAccess.selectSharedAgent`): terminal or pane id first, name
    /// fallback only when `terminal_id` is absent or empty.
    static func keepingOnlyAgent(_ target: String, named name: String?, in responseLine: String) -> Data? {
        guard var envelope = (try? JSONSerialization.jsonObject(with: Data(responseLine.utf8))) as? [String: Any],
              var result = envelope["result"] as? [String: Any],
              let agents = result["agents"] as? [[String: Any]] else { return nil }
        let matched = GuestAccess.selectSharedAgent(
            target: target, named: name, in: agents,
            terminalID: { $0["terminal_id"] as? String },
            paneID: { $0["pane_id"] as? String },
            name: { $0["name"] as? String })
        result["agents"] = matched.map { [$0] } ?? []
        envelope["result"] = result
        return try? JSONSerialization.data(withJSONObject: envelope)
    }
}

/// Keeps one live terminal's screen as its pane's last screen
/// (`ContentCacheScope.storeTerminalScreen`), but only once a keyframe's clear-and-seed has
/// been fed into the emulator. Until then the emulator is blank under last launch's kept
/// screen, sometimes for seconds (the first keyframe from an older server waits for the
/// history backfill first), and keeping it would replace that screen with "". After the
/// seed, a blank screen is a real erase and is kept.
public struct TerminalScreenKeeper: Sendable {
    public let cache: ContentCacheScope?
    public let pane: String
    /// Whether a keyframe's clear-and-seed feed has completed.
    public private(set) var seeded = false

    public init(cache: ContentCacheScope?, pane: String) {
        self.cache = cache
        self.pane = pane
    }

    /// A keyframe's clear-and-seed has been fed: the emulator shows the live screen.
    public mutating func seedFed() {
        seeded = true
    }

    /// Keeps the live screen, `rows` top first; `rows` is read only when it is kept.
    public func keep(_ rows: () -> [String]) {
        guard seeded, let cache else { return }
        cache.storeTerminalScreen(rows: rows(), pane: pane)
    }
}
