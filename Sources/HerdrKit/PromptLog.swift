import Foundation

// Server-side prompt log (`prompt_log.list`, `prompt_log.mark_read`, `prompt_log.changed`).
// Pure Swift / Foundation so decoding, machine fan-out merge, sorting, and sectioning are
// unit-tested on Linux in `Tests/HerdrKitTests/PromptLogTests.swift`.

/// Who sent the prompt. Unknown future values decode as `.owner`.
public enum PromptLogAuthor: String, Decodable, Equatable, Hashable, Sendable {
    case owner
    case guest

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PromptLogAuthor(rawValue: raw) ?? .owner
    }
}

/// How the prompt entered the pane. Unknown future values decode as `.chat`.
public enum PromptLogVia: String, Decodable, Equatable, Hashable, Sendable {
    case chat
    case terminal

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PromptLogVia(rawValue: raw) ?? .chat
    }
}

/// Lifecycle state of a logged prompt. Unknown future values are tolerated and treated as `.gone`
/// so a newer daemon never breaks decoding or leaves an unrecognised entry stuck in Working.
public enum PromptLogState: String, Decodable, Equatable, Hashable, Sendable {
    case queued
    case working
    case replied
    case stopped
    case gone

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PromptLogState(rawValue: raw) ?? .gone
    }

    /// True while the agent has not yet finished the turn (`queued` or `working`).
    public var isOpen: Bool {
        self == .queued || self == .working
    }

    /// True once the prompt reached a terminal state (`replied`, `stopped`, or `gone`).
    public var isFinished: Bool { !isOpen }
}

/// Guest metadata attached when `author == .guest`.
public struct PromptLogGuest: Decodable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// One logged prompt entry from `prompt_log.list`.
public struct PromptLogEntry: Decodable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let createdUnixMs: UInt64
    public let paneID: String
    public let terminalID: String
    public let agent: String?
    public let agentName: String?
    public let author: PromptLogAuthor
    public let guest: PromptLogGuest?
    public let via: PromptLogVia
    public let text: String?
    public let textTruncated: Bool
    public let state: PromptLogState
    public let repliedUnixMs: UInt64?
    public let reply: String?
    public var read: Bool
    /// Live, non-persisted flag computed by `prompt_log.list`: true when the pane is blocked
    /// or waiting for input and this is the pane's oldest open entry.
    public let needsYou: Bool

    public init(
        id: String,
        createdUnixMs: UInt64,
        paneID: String,
        terminalID: String,
        agent: String? = nil,
        agentName: String? = nil,
        author: PromptLogAuthor = .owner,
        guest: PromptLogGuest? = nil,
        via: PromptLogVia = .chat,
        text: String? = nil,
        textTruncated: Bool = false,
        state: PromptLogState,
        repliedUnixMs: UInt64? = nil,
        reply: String? = nil,
        read: Bool = false,
        needsYou: Bool = false
    ) {
        self.id = id
        self.createdUnixMs = createdUnixMs
        self.paneID = paneID
        self.terminalID = terminalID
        self.agent = agent
        self.agentName = agentName
        self.author = author
        self.guest = guest
        self.via = via
        self.text = text
        self.textTruncated = textTruncated
        self.state = state
        self.repliedUnixMs = repliedUnixMs
        self.reply = reply
        self.read = read
        self.needsYou = needsYou
    }

    enum CodingKeys: String, CodingKey {
        case id
        case createdUnixMs = "created_unix_ms"
        case paneID = "pane_id"
        case terminalID = "terminal_id"
        case agent
        case agentName = "agent_name"
        case author
        case guest
        case via
        case text
        case textTruncated = "text_truncated"
        case state
        case repliedUnixMs = "replied_unix_ms"
        case reply
        case read
        case needsYou = "needs_you"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        createdUnixMs = try c.decodeIfPresent(UInt64.self, forKey: .createdUnixMs) ?? 0
        paneID = try c.decodeIfPresent(String.self, forKey: .paneID) ?? ""
        terminalID = try c.decodeIfPresent(String.self, forKey: .terminalID) ?? ""
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        agentName = try c.decodeIfPresent(String.self, forKey: .agentName)
        author = try c.decodeIfPresent(PromptLogAuthor.self, forKey: .author) ?? .owner
        guest = try c.decodeIfPresent(PromptLogGuest.self, forKey: .guest)
        via = try c.decodeIfPresent(PromptLogVia.self, forKey: .via) ?? .chat
        text = try c.decodeIfPresent(String.self, forKey: .text)
        textTruncated = try c.decodeIfPresent(Bool.self, forKey: .textTruncated) ?? false
        state = try c.decodeIfPresent(PromptLogState.self, forKey: .state) ?? .gone
        repliedUnixMs = try c.decodeIfPresent(UInt64.self, forKey: .repliedUnixMs)
        reply = try c.decodeIfPresent(String.self, forKey: .reply)
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? false
        needsYou = try c.decodeIfPresent(Bool.self, forKey: .needsYou) ?? false
    }

    /// Best human-readable name for the target agent.
    public var displayAgentName: String {
        if let agentName = agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !agentName.isEmpty {
            return agentName
        }
        if let agent = agent?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty {
            return agent
        }
        return paneID
    }

    /// Single-line prompt text, falling back to "Typed in terminal" for terminal prompts without text.
    public var displayPrompt: String {
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text.replacingOccurrences(of: "\n", with: " ")
        }
        return via == .terminal ? "Typed in terminal" : ""
    }

    /// True when this entry has no prompt text and came from terminal keystrokes.
    public var isUntitledTerminalPrompt: Bool {
        via == .terminal && (text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Whether this entry is an unread finished reply that can be marked read.
    public var canMarkRead: Bool {
        state.isFinished && !read
    }

    /// The agent this prompt went to on its machine: its terminal (a pane keeps its terminal
    /// across a workspace move), else its pane.
    public var agentKey: String {
        terminalID.isEmpty ? "pane:\(paneID)" : "terminal:\(terminalID)"
    }
}

/// Response of `prompt_log.list`.
public struct PromptLogListResult: Decodable, Equatable, Sendable {
    public let entries: [PromptLogEntry]
    /// herdr's count of the whole log's open prompts and unread replies (for the
    /// `include_guests` asked), entries on older pages included.
    public let open: Int
    public let unread: Int
    public let revision: UInt64
    /// Cursor for the next older page (`before_id`); nil when the entries reach the oldest.
    public let nextBeforeID: String?

    public init(entries: [PromptLogEntry], open: Int, unread: Int, revision: UInt64,
                nextBeforeID: String? = nil) {
        self.entries = entries
        self.open = open
        self.unread = unread
        self.revision = revision
        self.nextBeforeID = nextBeforeID
    }

    enum CodingKeys: String, CodingKey {
        case entries, open, unread, revision
        case nextBeforeID = "next_before_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = try c.decodeIfPresent([PromptLogEntry].self, forKey: .entries) ?? []
        open = try c.decodeIfPresent(Int.self, forKey: .open) ?? 0
        unread = try c.decodeIfPresent(Int.self, forKey: .unread) ?? 0
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        let next = try c.decodeIfPresent(String.self, forKey: .nextBeforeID)
        nextBeforeID = (next?.isEmpty ?? true) ? nil : next
    }

    /// herdr keeps this many prompts: the most entries `paged` reads on its own.
    public static let logCapacity = 500

    /// One machine's log read from the newest page, following `before_id` while the entries hold
    /// fewer open prompts or unread replies than herdr counts. herdr caps a page by bytes as well
    /// as by rows, so a page can hold far fewer than the 200 asked for: the read is bounded by
    /// progress, not a page count. It stops at a cursor it already followed, a page that adds no
    /// entry, or `logCapacity` entries. An older page that fails ends the read with the pages
    /// before it. Entries are de-duplicated by id: a prompt added between two pages moves the
    /// older ones down.
    public static func paged(
        _ fetch: @Sendable (_ beforeID: String?) async throws -> PromptLogListResult
    ) async throws -> PromptLogListResult {
        var page = try await fetch(nil)
        var entries = page.entries
        var seen = Set(entries.map(\.id))
        var followed = Set<String>()
        while let before = page.nextBeforeID, entries.count < logCapacity,
              !holdsCounted(entries, page), followed.insert(before).inserted {
            guard let next = try? await fetch(before) else { break }
            let read = entries.count
            for entry in next.entries where seen.insert(entry.id).inserted {
                entries.append(entry)
            }
            page = next
            if entries.count == read { break }
        }
        return PromptLogListResult(entries: entries, open: page.open, unread: page.unread,
                                   revision: page.revision, nextBeforeID: page.nextBeforeID)
    }

    static func holdsCounted(_ entries: [PromptLogEntry], _ counts: PromptLogListResult) -> Bool {
        var open = 0
        var unread = 0
        for entry in entries {
            if entry.state.isOpen { open += 1 } else if !entry.read { unread += 1 }
        }
        return open >= counts.open && unread >= counts.unread
    }
}

/// Response of `prompt_log.mark_read`.
public struct PromptLogMarkReadResult: Decodable, Equatable, Sendable {
    public let marked: Int
    public let revision: UInt64

    public init(marked: Int, revision: UInt64) {
        self.marked = marked
        self.revision = revision
    }

    enum CodingKeys: String, CodingKey {
        case marked, revision
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        marked = try c.decodeIfPresent(Int.self, forKey: .marked) ?? 0
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
    }
}

/// Payload of the `prompt_log.changed` subscription event.
public struct PromptLogChanged: Decodable, Equatable, Sendable {
    public let revision: UInt64

    public init(revision: UInt64) {
        self.revision = revision
    }

    enum CodingKeys: String, CodingKey { case revision }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
    }
}

/// One line of `HerdrClient.subscribePromptLogChanges()`.
public enum PromptLogStreamLine: Sendable, Equatable {
    case started
    case changed(PromptLogChanged)
    case other

    /// Decodes one stream line. Throws `APIError` for a server error envelope; unknown shapes
    /// decode as `.other` so a newer server cannot break the stream.
    public static func decode(_ line: String) throws -> PromptLogStreamLine {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        if let failure = try? decoder.decode(ErrorEnvelope.self, from: data) { throw failure.error }
        guard let probe = try? decoder.decode(Probe.self, from: data) else { return .other }
        if probe.result?.type == "subscription_started" { return .started }
        guard let event = probe.event?.replacingOccurrences(of: ".", with: "_"),
              event == "prompt_log_changed",
              let change = try? decoder.decode(Payload.self, from: data).data
        else { return .other }
        return .changed(change)
    }

    private struct Probe: Decodable {
        struct Result: Decodable { let type: String? }
        let event: String?
        let result: Result?

        enum CodingKeys: String, CodingKey { case event, result }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            event = (try? c.decodeIfPresent(String.self, forKey: .event)) ?? nil
            result = (try? c.decodeIfPresent(Result.self, forKey: .result)) ?? nil
        }
    }

    private struct Payload: Decodable {
        let data: PromptLogChanged
    }
}

// MARK: - Request params (machine routing kept in one place)

/// Wire routing key shared by `prompt_log.list` and `prompt_log.mark_read` (same `machine`
/// field as `guest.list`).
enum PromptLogRouting {
    static func encodeMachine(_ machine: String?, into container: inout KeyedEncodingContainer<PromptLogListParams.CodingKeys>) throws {
        try container.encodeIfPresent(machine, forKey: .machine)
    }

    static func encodeMachine(_ machine: String?, into container: inout KeyedEncodingContainer<PromptLogMarkReadParams.CodingKeys>) throws {
        try container.encodeIfPresent(machine, forKey: .machine)
    }
}

struct PromptLogListParams: Encodable {
    let includeGuests: Bool
    let limit: Int
    let beforeID: String?
    let machine: String?

    enum CodingKeys: String, CodingKey {
        case includeGuests = "include_guests"
        case limit
        case beforeID = "before_id"
        case machine
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if includeGuests { try c.encode(true, forKey: .includeGuests) }
        try c.encode(limit, forKey: .limit)
        try c.encodeIfPresent(beforeID, forKey: .beforeID)
        try PromptLogRouting.encodeMachine(machine, into: &c)
    }
}

struct PromptLogMarkReadParams: Encodable {
    let ids: [String]?
    let all: Bool?
    let machine: String?

    enum CodingKeys: String, CodingKey {
        case ids, all, machine
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(ids, forKey: .ids)
        try c.encodeIfPresent(all, forKey: .all)
        try PromptLogRouting.encodeMachine(machine, into: &c)
    }
}

// MARK: - Multi-machine merge, sort, and sectioning (pure, Linux-testable)

/// Entries fetched from one machine (`machineAlias == nil` is the connected machine).
public struct PromptLogMachineBatch: Equatable, Sendable {
    public let machineAlias: String?
    public let machineLabel: String
    public let entries: [PromptLogEntry]
    /// herdr's open/unread totals for the whole log (nil when not read from herdr).
    public let open: Int?
    public let unread: Int?
    /// The `include_guests` the totals were read with.
    public let countedGuests: Bool
    /// herdr has older entries than these (the paged read stopped before the log's start):
    /// read-once-seen cannot rule out an unread older prompt competing for a reply's turn.
    public let hasOlder: Bool

    public init(machineAlias: String?, machineLabel: String, entries: [PromptLogEntry],
                open: Int? = nil, unread: Int? = nil, countedGuests: Bool = false,
                hasOlder: Bool = false) {
        self.machineAlias = machineAlias
        self.machineLabel = machineLabel
        self.entries = entries
        self.open = open
        self.unread = unread
        self.countedGuests = countedGuests
        self.hasOlder = hasOlder
    }

    /// What this machine has waiting on the owner: herdr's unread total when it was read with
    /// the guest filter shown, else (until the read the filter's change asks for) the unread
    /// replies among the entries, plus the prompts shown needing the owner. Working and queued
    /// prompts are not counted; herdr reports no needs-you total. An agent needing the owner
    /// counts once, however many of its prompts wait.
    public func badgeCount(includeGuests: Bool) -> Int {
        let shown = entries.filter { includeGuests || $0.author != .guest }
        let needsYou = Set(shown.filter { $0.state.isOpen && $0.needsYou }.map(\.agentKey)).count
        if open != nil, let unread, countedGuests == includeGuests { return unread + needsYou }
        return needsYou + shown.filter { !$0.state.isOpen && !$0.read }.count
    }

    /// The batch with the finished replies `ids` read. herdr's unread total is lowered by those
    /// the batch still shows unread (herdr never unmarks a reply: one shown read is off its total
    /// already), and never below the unread replies still shown, which pages read at different
    /// revisions can leave it.
    public func markingRead(_ ids: [String]) -> PromptLogMachineBatch {
        let wanted = Set(ids)
        var marked = 0
        var stillUnread = 0
        var updated = entries
        for index in updated.indices where updated[index].canMarkRead {
            if wanted.contains(updated[index].id) {
                updated[index].read = true
                marked += 1
            } else {
                stillUnread += 1
            }
        }
        let lowered = unread.map { max($0 - marked, stillUnread) }
        return PromptLogMachineBatch(machineAlias: machineAlias, machineLabel: machineLabel,
                                     entries: updated, open: open, unread: lowered,
                                     countedGuests: countedGuests, hasOlder: hasOlder)
    }
}

/// One `prompt_log.mark_read` sent to a machine: the finished replies shown read here, by id,
/// sent as those ids or, when `all`, as `all: true`. herdr's `all` marks every reply finished
/// when it runs the write; only those shown when it was sent show read here, so a reply that
/// finishes after it stays new.
public struct PromptLogMark: Equatable, Sendable {
    public let machineAlias: String?
    public let ids: [String]
    public let all: Bool

    public init(machineAlias: String?, ids: [String], all: Bool = false) {
        self.machineAlias = machineAlias
        self.ids = ids
        self.all = all
    }

    /// Batches keyed by `machineAlias ?? ""` with `marks` applied: the last reads with the marks
    /// still in flight over them (what is shown), or with the marks herdr took (what is kept: a
    /// refused one leaves its replies unread).
    public static func apply(
        _ marks: [PromptLogMark],
        to batches: [String: PromptLogMachineBatch]
    ) -> [String: PromptLogMachineBatch] {
        var out = batches
        for mark in marks {
            let key = mark.machineAlias ?? ""
            if let batch = out[key] { out[key] = batch.markingRead(mark.ids) }
        }
        return out
    }

    /// What "Mark all read" sends to each machine with an unread reply shown: the shown unread
    /// replies' ids, sent as `all: true` when guests' prompts are included (else `all` would also
    /// mark the hidden guests' ones read). Either way only those show read here.
    public static func markAll(
        _ batches: [PromptLogMachineBatch],
        includeGuests: Bool
    ) -> [PromptLogMark] {
        batches.compactMap { batch -> PromptLogMark? in
            let ids = batch.entries
                .filter { $0.canMarkRead && (includeGuests || $0.author != .guest) }
                .map(\.id)
            guard !ids.isEmpty else { return nil }
            return PromptLogMark(machineAlias: batch.machineAlias, ids: ids, all: includeGuests)
        }
        .sorted { ($0.machineAlias ?? "") < ($1.machineAlias ?? "") }
    }
}

/// A mark shown read over the reads: `acked` is when herdr took it, on the sequence reads are
/// started on (nil while it is being sent; a refused one is dropped at once).
public struct PromptLogPendingMark: Equatable, Sendable {
    public let mark: PromptLogMark
    public let send: Int
    public var acked: Int?

    public init(mark: PromptLogMark, send: Int, acked: Int? = nil) {
        self.mark = mark
        self.send = send
        self.acked = acked
    }

    /// The marks still shown once a read started at `started` is merged: those being sent, and
    /// those herdr took until a read of their machine started after the ack lands (`fresh`). A
    /// read started before may still show the replies unread, and a failed read keeps such a
    /// batch. A mark on a machine no longer loaded (`loaded`) goes.
    public static func settle(
        _ marks: [PromptLogPendingMark],
        loaded: Set<String>,
        fresh: Set<String>,
        started: Int
    ) -> [PromptLogPendingMark] {
        marks.filter { pending in
            guard let acked = pending.acked else { return true }
            let key = pending.mark.machineAlias ?? ""
            return loaded.contains(key) && !(fresh.contains(key) && started > acked)
        }
    }
}

/// One prompt log entry paired with the machine it came from.
public struct PromptLogItem: Equatable, Hashable, Identifiable, Sendable {
    public let entry: PromptLogEntry
    /// Nil for the connected machine; peer alias for a federated machine.
    public let machineAlias: String?
    public let machineLabel: String

    public init(entry: PromptLogEntry, machineAlias: String?, machineLabel: String) {
        self.entry = entry
        self.machineAlias = machineAlias
        self.machineLabel = machineLabel
    }

    public var id: String { "\(machineAlias ?? "")|\(entry.id)" }

    /// The agent the prompt went to, across machines.
    var agentID: String { "\(machineAlias ?? "")|\(entry.agentKey)" }

    /// The pane id to open in the app: alias-qualified (`<alias>/<pane_id>`) when the entry
    /// belongs to a federated machine and is not already prefixed.
    public var qualifiedPaneID: String {
        guard let alias = machineAlias, !alias.isEmpty else { return entry.paneID }
        let prefix = "\(alias)/"
        return entry.paneID.hasPrefix(prefix) ? entry.paneID : "\(prefix)\(entry.paneID)"
    }

    /// The agent the prompt was sent to on the current board, live or archived. A known
    /// terminal id decides it alone (a pane keeps its terminal across a workspace move, while
    /// its pane id changes and may be reused by another terminal); only an entry without one is
    /// matched by pane id. A saved machine's log names its terminals as that machine knows them
    /// (`t1`), while the board qualifies them with the machine's alias (`<alias>/t1`, herdr
    /// qualify_remote_id): both are compared within the entry's machine, unqualified.
    public func matchedAgent(in agents: [AgentInfo]) -> AgentInfo? {
        guard entry.terminalID.isEmpty else {
            let terminal = machineLocal(entry.terminalID)
            return agents.first {
                $0.machineID == machineAlias && $0.terminalID.map(machineLocal) == terminal
            }
        }
        let qualified = qualifiedPaneID
        return agents.first { $0.paneID == qualified }
    }

    /// `id` without the entry's machine's `<alias>/` prefix; the connected machine's as is.
    private func machineLocal(_ id: String) -> String {
        guard let alias = machineAlias, !alias.isEmpty else { return id }
        let prefix = "\(alias)/"
        return id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
    }

    /// Where the prompt's terminal is now, the one answer for both a row's status and its Open
    /// (herdrup #1012). `agents` is the whole board, archived agents included, so an archived
    /// terminal keeps its name and avatar; `livePaneIDs` is the census of panes herdr still
    /// lists (`nil`: no census, every pane counts as live, as `AgentList` reads it).
    ///
    /// A known terminal opens only its own live pane: never whatever pane now holds its old
    /// pane id, and never a pane the census no longer lists. Only an entry without a terminal
    /// id opens its pane id.
    public func target(in agents: [AgentInfo], livePaneIDs: Set<String>?) -> PromptLogTarget {
        let agent = matchedAgent(in: agents)
        if let agent, agent.isArchived { return .archived(agent) }
        let paneID: String
        if entry.terminalID.isEmpty {
            paneID = qualifiedPaneID
        } else {
            guard let agent else { return .unavailable(nil) }
            paneID = agent.paneID
        }
        guard !paneID.isEmpty, livePaneIDs.map({ $0.contains(paneID) }) ?? true else {
            return .unavailable(agent)
        }
        return .live(paneID: paneID, agent: agent)
    }
}

/// Where a prompt history row's terminal is (`PromptLogItem.target(in:livePaneIDs:)`).
public enum PromptLogTarget: Equatable, Sendable {
    /// Open shows this pane; `agent` is the board's agent in it, when there is one.
    case live(paneID: String, agent: AgentInfo?)
    /// The terminal is archived: nothing opens, its board metadata still names it.
    case archived(AgentInfo)
    /// The terminal is no longer on the board, or its pane is not in the live census.
    case unavailable(AgentInfo?)

    /// The board's agent for the prompt's terminal, live, archived or stopped.
    public var agent: AgentInfo? {
        switch self {
        case .live(_, let agent), .unavailable(let agent): return agent
        case .archived(let agent): return agent
        }
    }

    /// The pane Open shows; nil when nothing opens.
    public var paneID: String? {
        if case .live(let paneID, _) = self { return paneID }
        return nil
    }
}

/// Section classification matching the D3 "Sections" layout.
public enum PromptLogSection: Equatable, Sendable {
    case needsYou
    case working
    case newReplies
    case earlier

    public static func classify(_ entry: PromptLogEntry) -> PromptLogSection {
        if entry.state.isOpen {
            return entry.needsYou ? .needsYou : .working
        }
        return entry.read ? .earlier : .newReplies
    }
}

/// Merged, sorted, and sectioned prompt log across all machines.
public struct PromptLogBoard: Equatable, Sendable {
    public let needsYou: [PromptLogItem]
    public let working: [PromptLogItem]
    public let newReplies: [PromptLogItem]
    public let earlier: [PromptLogItem]

    public static let empty = PromptLogBoard(needsYou: [], working: [], newReplies: [], earlier: [])

    public init(
        needsYou: [PromptLogItem],
        working: [PromptLogItem],
        newReplies: [PromptLogItem],
        earlier: [PromptLogItem]
    ) {
        self.needsYou = needsYou
        self.working = working
        self.newReplies = newReplies
        self.earlier = earlier
    }

    /// What the top bar clock badge counts: prompts needing the owner and unread replies.
    public var badgeCount: Int { needsYou.count + newReplies.count }
    public var hasUnreadReplies: Bool { !newReplies.isEmpty }
    public var isEmpty: Bool {
        needsYou.isEmpty && working.isEmpty && newReplies.isEmpty && earlier.isEmpty
    }

    /// Merges per-machine batches, filters guests unless `includeGuests` is true, sorts newest
    /// first (`createdUnixMs` descending, tie-breaking by `id` descending), and partitions into
    /// the four D3 sections. The open sections show one prompt per agent (owner, 2026-12-01:
    /// you wait on an agent, not on each prompt sent while it worked): the one that needs you
    /// if any, else its newest. The others come back as replies once the agent answers them.
    public static func build(from batches: [PromptLogMachineBatch], includeGuests: Bool) -> PromptLogBoard {
        var items: [PromptLogItem] = []
        for batch in batches {
            for entry in batch.entries {
                if entry.author == .guest && !includeGuests { continue }
                items.append(PromptLogItem(entry: entry, machineAlias: batch.machineAlias,
                                           machineLabel: batch.machineLabel))
            }
        }
        items.sort { lhs, rhs in
            if lhs.entry.createdUnixMs != rhs.entry.createdUnixMs {
                return lhs.entry.createdUnixMs > rhs.entry.createdUnixMs
            }
            return lhs.id > rhs.id
        }
        var shown: [String: PromptLogItem] = [:]
        for item in items where item.entry.state.isOpen {
            let current = shown[item.agentID]
            if current == nil || item.entry.needsYou && current?.entry.needsYou == false {
                shown[item.agentID] = item
            }
        }
        var needsYou: [PromptLogItem] = []
        var working: [PromptLogItem] = []
        var newReplies: [PromptLogItem] = []
        var earlier: [PromptLogItem] = []
        for item in items {
            if item.entry.state.isOpen && shown[item.agentID]?.id != item.id { continue }
            switch PromptLogSection.classify(item.entry) {
            case .needsYou: needsYou.append(item)
            case .working: working.append(item)
            case .newReplies: newReplies.append(item)
            case .earlier: earlier.append(item)
            }
        }
        return PromptLogBoard(needsYou: needsYou, working: working,
                              newReplies: newReplies, earlier: earlier)
    }
}

/// Tracks which prompt-history toolbar button currently owns the open popover/sheet,
/// ensuring at most one popover is presented at a time when multiple clocks are visible
/// simultaneously (e.g. Agents sidebar and agent detail header on wide layouts).
public struct PromptLogPopoverState: Equatable, Sendable {
    public private(set) var activeSourceID: String?

    public init(activeSourceID: String? = nil) {
        self.activeSourceID = activeSourceID
    }

    public func isPresented(for sourceID: String) -> Bool {
        activeSourceID == sourceID
    }

    public mutating func setPresented(_ presented: Bool, for sourceID: String) {
        if presented {
            activeSourceID = sourceID
        } else if activeSourceID == sourceID {
            activeSourceID = nil
        }
    }

    public mutating func dismiss() {
        activeSourceID = nil
    }
}

/// Whether each machine answered its last `prompt_log.list`, by alias (`""` for the connected
/// herdr), and whether the connected herdr named its saved machines, so prompt history says it
/// has no prompts only once every machine answered.
public struct PromptLogReads: Equatable, Sendable {
    private var answered: [String: Bool] = [:]
    /// The last `machine.status` failed: a saved machine may be missing from those read.
    public private(set) var savedMachinesFailed = false

    public init() {}

    /// `answered` is false when the read failed. A machine without prompt history answered too.
    public mutating func record(alias: String?, answered: Bool) {
        self.answered[alias ?? ""] = answered
    }

    /// `answered` is false when `machine.status` failed. A herdr without it answered too.
    public mutating func recordSavedMachines(answered: Bool) {
        savedMachinesFailed = !answered
    }

    /// Forgets every machine's `prompt_log.list`; a failed `machine.status` still has to be
    /// read again.
    public mutating func reset() {
        answered = [:]
    }

    /// Forgets removed machines, so one added again is not read yet.
    public mutating func prune(keepingAliases active: Set<String>) {
        answered = answered.filter { $0.key.isEmpty || active.contains($0.key) }
    }

    /// Names the machines whose last read failed, or none when only a saved machine nobody
    /// named may be missing; nil when nothing failed.
    public func failureNote(for machines: [GuestMachine]) -> String? {
        let failed = machines.filter { answered[$0.alias ?? ""] == false }
        guard !failed.isEmpty else { return savedMachinesFailed ? "Couldn't load prompts" : nil }
        return "Couldn't load prompts: " + failed.map(\.label).joined(separator: ", ")
    }

    /// What prompt history says when it has no prompt to list.
    public func emptyText(for machines: [GuestMachine]) -> String {
        if let note = failureNote(for: machines) { return note }
        return machines.allSatisfy { answered[$0.alias ?? ""] == true } ? "No recent prompts" : "Loading…"
    }
}

/// Tracks federated peers that answered `unsupported` / unknown method for `prompt_log.list` so
/// ambient and event-driven refreshes skip them until `reprobeInterval` elapses, a peer's live
/// reachability changes, the peer leaves and rejoins, or an explicit sheet open forces a re-probe
/// (and, when that one fails for a passing reason, until the peer answers again).
public struct PromptLogPeerFilter: Equatable, Sendable {
    public static let defaultReprobeInterval: TimeInterval = 600

    public let reprobeInterval: TimeInterval
    private var unsupportedAt: [String: TimeInterval] = [:]
    private var clearedSeq: [String: Int] = [:]

    public init(reprobeInterval: TimeInterval = defaultReprobeInterval) {
        self.reprobeInterval = reprobeInterval
    }

    /// True when `alias` (nil or `""` for the connected local herdr) should be queried in a
    /// refresh pass at `now`. When `onlyAliases` is non-nil (e.g. `[""]` on local
    /// `prompt_log.changed`), only aliases in that set are queried. When `includeUnsupported` is
    /// true (e.g. user opened the prompt-history sheet), cached unsupported peers are re-probed.
    public func shouldQuery(
        alias: String?,
        now: TimeInterval,
        onlyAliases: Set<String>? = nil,
        includeUnsupported: Bool = false
    ) -> Bool {
        let key = alias ?? ""
        if let onlyAliases, !onlyAliases.contains(key) {
            return false
        }
        if !includeUnsupported, !key.isEmpty, let seenAt = unsupportedAt[key], now - seenAt < reprobeInterval {
            return false
        }
        return true
    }

    /// Records `alias` as lacking `prompt_log` unless a newer reachability/reconnect clear
    /// (`clearedSeq[alias] > startedSeq`) happened while the pass was in flight.
    public mutating func recordUnsupported(alias: String?, at now: TimeInterval, startedSeq: Int? = nil) {
        guard let alias, !alias.isEmpty else { return }
        if let startedSeq, let cleared = clearedSeq[alias], cleared > startedSeq {
            return
        }
        unsupportedAt[alias] = now
    }

    public mutating func recordSupported(alias: String?) {
        guard let alias, !alias.isEmpty else { return }
        unsupportedAt.removeValue(forKey: alias)
    }

    /// A read of `alias` failed for a passing reason: the next poll asks again, so its failure
    /// does not outlast it (herdrup#1595).
    public mutating func recordFailed(alias: String?) {
        unsupportedAt.removeValue(forKey: alias ?? "")
    }

    /// Clears cached unsupported peers whose `PeerSummary.reachability` changed (e.g. peer
    /// restarted/upgraded and reconnected), and ALWAYS stamps `clearedSeq` for any peer whose
    /// reachability changed — even when `unsupportedAt` is still empty — so a stale `unsupported`
    /// reply from an in-flight first probe cannot poison a peer that upgraded mid-probe (#1451).
    /// Peers absent from `next` (e.g. a saved federated machine with zero agents on the board)
    /// are left untouched; `prune(keepingAliases:)` handles removed machines (#1309).
    @discardableResult
    public mutating func clearReconnected(
        previous: [PeerSummary],
        next: [PeerSummary],
        seq: Int
    ) -> [String] {
        let prevByAlias = Dictionary(uniqueKeysWithValues: previous.map { ($0.alias, $0.reachability) })
        var cleared: [String] = []
        for peer in next {
            if prevByAlias[peer.alias] != peer.reachability {
                clearedSeq[peer.alias] = seq
                if unsupportedAt.removeValue(forKey: peer.alias) != nil {
                    cleared.append(peer.alias)
                }
            }
        }
        return cleared
    }

    public mutating func prune(keepingAliases active: Set<String>) {
        unsupportedAt = unsupportedAt.filter { active.contains($0.key) }
    }

    public mutating func reset() {
        unsupportedAt.removeAll()
        clearedSeq.removeAll()
    }
}
