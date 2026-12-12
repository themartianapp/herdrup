import Foundation

// A guest's view of the shared agent's Gram (herdrup#338), over the guest relay. The host
// decides what is visible: the granted agent's own Grams to the owner since the grant, plus
// the guest's own posts to it. The owner's read, claim and origin fields never reach a
// guest; `read` is the guest's own mark.

/// A file on a Gram a guest can see. `mime` and `sha256` may be absent on the wire.
public struct GuestGramFile: Decodable, Sendable, Equatable {
    public let name: String
    public let size: UInt64
    public let mime: String
    public let sha256: String?

    public init(name: String, size: UInt64, mime: String = "", sha256: String? = nil) {
        self.name = name
        self.size = size
        self.mime = mime
        self.sha256 = sha256
    }

    enum CodingKeys: String, CodingKey { case name, size, mime, sha256 }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        size = try c.decode(UInt64.self, forKey: .size)
        mime = try c.decodeIfPresent(String.self, forKey: .mime) ?? ""
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256)
    }

    public var displaySize: String { GramFile.displaySize(of: size) }

    /// The owner's file metadata for the same file (no checksum when the host sent none).
    public var gramFile: GramFile { GramFile(name: name, size: size, mime: mime, sha256: sha256 ?? "") }
}

/// One Gram in the guest's list.
public struct GuestGramMessage: Decodable, Identifiable, Sendable, Equatable {
    public let id: String
    public let direction: GramDirection
    /// The agent for its Grams; the guest's own name on the guest's posts.
    public let from: String
    /// The target agent on the guest's own posts (notably in folder shares with multiple members).
    public let to: String?
    public let text: String
    public let createdUnixMs: UInt64
    public let file: GuestGramFile?
    /// The file the host store's attachment budget expired (herdr#298): what was there, with
    /// no bytes to fetch. Never openable; nil when `file` is present, and absent from hosts
    /// predating it.
    public let expiredFile: GuestGramFile?
    /// The guest has seen it. `var` for the optimistic flip after `gram.mark_read`.
    public var read: Bool

    public init(id: String, direction: GramDirection, from: String, to: String? = nil, text: String,
                createdUnixMs: UInt64, file: GuestGramFile? = nil, expiredFile: GuestGramFile? = nil,
                read: Bool) {
        self.id = id
        self.direction = direction
        self.from = from
        self.to = to.flatMap { $0.isEmpty ? nil : $0 }
        self.text = text
        self.createdUnixMs = createdUnixMs
        self.file = file
        self.expiredFile = file == nil ? expiredFile : nil
        self.read = read
    }

    enum CodingKeys: String, CodingKey {
        case id, direction, from, to, text, file, read
        case expiredFile = "expired_file"
        case createdUnixMs = "created_unix_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        direction = try c.decode(GramDirection.self, forKey: .direction)
        from = try c.decode(String.self, forKey: .from)
        to = try c.decodeIfPresent(String.self, forKey: .to).flatMap { $0.isEmpty ? nil : $0 }
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        createdUnixMs = try c.decode(UInt64.self, forKey: .createdUnixMs)
        file = try c.decodeIfPresent(GuestGramFile.self, forKey: .file)
        expiredFile = try file == nil ? c.decodeIfPresent(GuestGramFile.self, forKey: .expiredFile) : nil
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? false
    }

    /// The agent sent it (as opposed to the guest's own post).
    public var isFromAgent: Bool { direction == .agentToOwner }
    /// Only the agent's Grams can be unread; the guest wrote their own.
    public var isUnread: Bool { isFromAgent && !read }
    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdUnixMs) / 1000.0) }

    /// This Gram as the owner's feed draws it (the app's `GramRow`): the agent's Grams come
    /// from the agent, and the guest's own posts are addressed to `self.to ?? agent`, so they
    /// read "Delivered to <agent>" under the bubble (including per-member targets in folder
    /// shares). The guest's read mark stands in for the owner's; there is no queue claim or
    /// federated machine on a guest's projection. `machineLabel`, when given, is what tells
    /// this agent apart from another share's of the same name ("Jerry · Studio"): the sender
    /// line reads "name · <machineLabel>".
    public func gramMessage(agent: String, machineLabel: String? = nil) -> GramMessage {
        GramMessage(
            id: id, direction: direction, from: from, to: isFromAgent ? nil : (to ?? agent), text: text,
            createdUnixMs: createdUnixMs, readByOwner: read,
            file: file.map(\.gramFile), expiredFile: expiredFile.map(\.gramFile),
            machineLabel: isFromAgent ? machineLabel : nil)
    }
}

/// The host's answer to a guest's `gram.post`: its guest projection of the stored message
/// (`project_gram_sent`), which carries none of the owner's direction, claim or read fields.
/// Only `id` is required; the rest is informational.
public struct GuestGramPostReceipt: Decodable, Sendable, Equatable {
    public let id: String
    public let from: String?
    public let to: String?
    public let text: String?
    public let createdUnixMs: UInt64?
    public let file: GuestGramFile?

    enum CodingKeys: String, CodingKey {
        case id, from, to, text, file
        case createdUnixMs = "created_unix_ms"
    }
}

/// `gram.post` result as a guest sees it: only `message` is decoded.
struct GuestGramPostResult: Decodable {
    let message: GuestGramPostReceipt
}

/// One page of the guest's `gram.list`, newest first.
public struct GuestGramPage: Decodable, Sendable, Equatable {
    public let messages: [GuestGramMessage]
    /// Older messages remain; absent reads as "this is everything".
    public let hasMore: Bool

    public init(messages: [GuestGramMessage], hasMore: Bool = false) {
        self.messages = messages
        self.hasMore = hasMore
    }

    enum CodingKeys: String, CodingKey {
        case messages
        case hasMore = "has_more"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messages = try c.decodeIfPresent([GuestGramMessage].self, forKey: .messages) ?? []
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
    }

    /// Unread Grams from the agent on this page.
    public var unreadCount: Int { messages.filter(\.isUnread).count }
}

/// Whether a grant has shown unread Grams ready to mark read now, waiting out a failure
/// backoff, or nothing awaiting a mark-read.
public enum GuestGramReadSchedule: Equatable, Sendable {
    /// All shown Grams are already read or currently have a mark-read in flight.
    case idle
    /// At least one shown unread Gram is eligible to send right now.
    case readyNow
    /// All non-in-flight shown unread Grams are waiting out failure backoff until `Date`.
    case retryAt(Date)
}

/// Snapshot of a selection's shown-unread work and retry eligibility, used to drive read
/// reconciliation only when eligible unread work or backoff state changes rather than on
/// every unrelated inbox revision.
public struct GuestGramReadWork: Equatable, Sendable {
    public struct GrantWork: Equatable, Sendable {
        public let grant: String
        /// Shown unread IDs with no active failure backoff (eligible immediately).
        public let readyIDs: [String]
        /// Earliest recorded failure-backoff expiry among non-in-flight shown unread IDs.
        public let earliestRetryAt: Date?

        public init(grant: String, readyIDs: [String], earliestRetryAt: Date?) {
            self.grant = grant
            self.readyIDs = readyIDs
            self.earliestRetryAt = earliestRetryAt
        }
    }

    public let grants: [GrantWork]

    public var isEmpty: Bool { grants.isEmpty }

    public init(grants: [GrantWork] = []) {
        self.grants = grants
    }
}

/// Which of the guest's unread Grams to send in `gram.mark_read`, so marking read can't loop.
/// The list flips a mark optimistically and flips it back when the host refuses; a view that
/// marks on every list change would then re-send at once, forever. An id already in flight is
/// never sent twice, and an id the host refused waits out a backoff that doubles on each
/// failure (5 s up to 5 min) before it is sent again.
public struct GuestGramReadMarks: Sendable {
    public static let initialBackoff: TimeInterval = 5
    public static let maxBackoff: TimeInterval = 300

    private var inFlight: Set<String> = []
    private var retryAt: [String: Date] = [:]
    private var backoff: [String: TimeInterval] = [:]
    /// Counts confirmed reads: `succeeded` stamps each confirmed ID with the next value.
    /// A list request captures this BEFORE it is sent and passes it back when applying the
    /// reply, so an older list answer started before confirmation cannot revert a confirmed
    /// read back to unread.
    public private(set) var readStamp = 0
    private var confirmedReads: [String: Int] = [:]

    public init() {}

    /// The ids of `unread` to send now, which are then in flight until `succeeded` or `failed`.
    public mutating func begin(unread: [String], now: Date) -> [String] {
        let ready = unread.filter { id in
            !inFlight.contains(id) && (retryAt[id].map { $0 <= now } ?? true)
        }
        inFlight.formUnion(ready)
        return ready
    }

    public mutating func succeeded(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        readStamp += 1
        let stamp = readStamp
        for id in ids {
            inFlight.remove(id)
            retryAt[id] = nil
            backoff[id] = nil
            confirmedReads[id] = stamp
        }
    }

    public mutating func failed(_ ids: [String], now: Date) {
        for id in ids {
            inFlight.remove(id)
            let wait = backoff[id].map { min($0 * 2, Self.maxBackoff) } ?? Self.initialBackoff
            backoff[id] = wait
            retryAt[id] = now.addingTimeInterval(wait)
        }
    }

    /// Releases `ids` from in-flight after cooperative task cancellation without starting or
    /// escalating failure backoff.
    public mutating func cancel(_ ids: [String]) {
        for id in ids {
            inFlight.remove(id)
        }
    }

    /// Clears recorded failure backoffs (e.g. on tab return, foreground, pull-to-refresh,
    /// or reconnect recovery) while preserving currently in-flight marks and confirmed-read
    /// stamps. Returns `true` if any backoff state was cleared.
    @discardableResult
    public mutating func resetBackoff() -> Bool {
        let hadBackoff = !retryAt.isEmpty || !backoff.isEmpty
        retryAt.removeAll()
        backoff.removeAll()
        return hadBackoff
    }

    /// Scheduling status for `unread` at `now`: `.readyNow` if any non-in-flight ID can be
    /// sent immediately, `.retryAt(earliest)` if all non-in-flight IDs are in backoff, or
    /// `.idle` if none remain.
    public func schedule(unread: [String], now: Date = Date()) -> GuestGramReadSchedule {
        let plan = dispatchPlan(unread: unread, now: now)
        if plan.readyNow { return .readyNow }
        return plan.earliestRetryAt.map(GuestGramReadSchedule.retryAt) ?? .idle
    }

    /// Evaluates both immediate send eligibility and the earliest future backoff expiry among
    /// non-in-flight `unread` IDs at `now`.
    public func dispatchPlan(unread: [String], now: Date = Date()) -> (readyNow: Bool, earliestRetryAt: Date?) {
        var readyNow = false
        var earliestRetry: Date?
        for id in unread where !inFlight.contains(id) {
            if let due = retryAt[id], due > now {
                earliestRetry = earliestRetry.map { min($0, due) } ?? due
            } else {
                readyNow = true
            }
        }
        return (readyNow, earliestRetry)
    }

    /// Summarizes non-in-flight `unread` IDs into immediately eligible IDs (no recorded
    /// backoff) and the earliest recorded backoff expiry, independent of wall clock.
    public func workSummary(unread: [String]) -> (readyIDs: [String], earliestRetryAt: Date?) {
        var ready: [String] = []
        var earliestRetry: Date?
        for id in unread where !inFlight.contains(id) {
            if let due = retryAt[id] {
                earliestRetry = earliestRetry.map { min($0, due) } ?? due
            } else {
                ready.append(id)
            }
        }
        return (ready, earliestRetry)
    }

    /// A mark is on its way to the host: a list fetched meanwhile still shows it read.
    public func isMarking(_ id: String) -> Bool { inFlight.contains(id) }

    /// True when `id` must remain read in a list answer requested at `askedReadStamp`:
    /// either its mark-read is currently in flight, or its mark-read was confirmed after
    /// that list request began.
    public func preservesRead(_ id: String, askedAt askedReadStamp: Int) -> Bool {
        if inFlight.contains(id) { return true }
        if let stamp = confirmedReads[id], stamp > askedReadStamp { return true }
        return false
    }

    /// Drops confirmed-read stamps that a head list request sent at `askedReadStamp` could
    /// already reflect, keeping only reads confirmed after that request began.
    public mutating func settleConfirmedReads(askedAt askedReadStamp: Int) {
        confirmedReads = confirmedReads.filter { $0.value > askedReadStamp }
    }
}

/// Where a tapped push for a shared agent goes. Guest pushes carry a `herdr_guest` object
/// naming the invite's host and the guest, so the app opens that share's own screens and
/// never an owner screen, whatever other keys the payload also carries.
public struct GuestPushRoute: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// A new Gram: the share's Gram tab.
        case gram
        /// A status change (needs you, finished, died), or a kind this build doesn't know:
        /// the share's terminal.
        case status
    }

    public let hostID: String
    public let guestID: String?
    public let kind: Kind
    public let gramID: String?
    /// Present on folder-share guest pushes (`herdr_guest.folder_id`).
    public let folderID: String?
    /// Target terminal/pane id of the folder member that triggered the push (`herdr_guest.target`).
    public let target: String?
    /// Agent name of the folder member that triggered the push (`herdr_guest.agent_name`).
    public let agentName: String?

    public init(hostID: String, guestID: String?, kind: Kind, gramID: String? = nil,
                folderID: String? = nil, target: String? = nil, agentName: String? = nil) {
        self.hostID = hostID
        self.guestID = guestID
        self.kind = kind
        self.gramID = gramID
        self.folderID = folderID
        self.target = target
        self.agentName = agentName
    }

    /// Nil when the payload is not a guest push (no `herdr_guest.host_id`).
    public init?(userInfo: [AnyHashable: Any]) {
        guard let guest = userInfo["herdr_guest"] as? [String: Any],
              let hostID = guest["host_id"] as? String, !hostID.isEmpty
        else { return nil }
        let guestID = (guest["guest_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let gramID = (guest["gram_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let folderID = (guest["folder_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let target = (guest["target"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let agentName = (guest["agent_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.init(hostID: hostID, guestID: guestID,
                  kind: guest["kind"] as? String == "gram" ? .gram : .status, gramID: gramID,
                  folderID: folderID, target: target, agentName: agentName)
    }

    /// The share this push is for: the one on its host held as its guest. Nil when the
    /// phone no longer holds it (left, or another install's guest).
    public func access(in shares: [GuestAccess]) -> GuestAccess? {
        shares.first { share in
            share.endpoint.hostID == hostID && (guestID == nil || share.guestID == guestID)
        }
    }
}

/// What a tapped notification opens. A payload that carries `herdr_guest` at all is a guest
/// push, and its classification ends there: a well-formed one opens its share, a malformed
/// one opens nothing. Its other keys (`gram`, `pane_id`) are never read, so no guest push,
/// malformed or mixed, can open an owner screen.
public enum PushTapTarget: Equatable, Sendable {
    /// A guest push naming its host: open that share, if the phone holds it.
    case guest(GuestPushRoute)
    /// A guest push without a usable host: drop the tap.
    case droppedGuest
    /// The owner's Gram page.
    case ownerGram
    /// The owner's pane.
    case ownerPane(String)
    /// Another device of the HerdrUp account asks to be paired (category `pair_request`,
    /// the request id in `request_id`): open "Pair ‹device›?" on it.
    case pairRequest(String)
    /// The "Tap to dictate" notification a background DJI Mic press posted: start dictating.
    case voiceDictation
    /// Nothing to open.
    case none

    public init(userInfo: [AnyHashable: Any]) {
        if userInfo["herdr_guest"] != nil {
            self = GuestPushRoute(userInfo: userInfo).map(PushTapTarget.guest) ?? .droppedGuest
        } else if (userInfo["aps"] as? [String: Any])?["category"] as? String == "pair_request" {
            let id = userInfo["request_id"] as? String ?? ""
            self = id.isEmpty ? .none : .pairRequest(id)
        } else if VoiceDictationNotification.matches(userInfo) {
            self = .voiceDictation
        } else if userInfo["gram"] as? Bool == true {
            self = .ownerGram
        } else if let paneID = userInfo["pane_id"] as? String, !paneID.isEmpty {
            self = .ownerPane(paneID)
        } else {
            self = .none
        }
    }
}

/// The guest's Gram list and the calls that change it: newest page, older pages, read marks.
///
/// Refreshes start from many places (the host's features arriving, a tab change, a push, a
/// pull) and each runs over its own relay session, so they can finish out of order. Every
/// fetch takes a token from `AgentRosterLoadGate` and applies only while it is still the
/// newest, so an older answer can never hide a Gram a newer one showed. `onChange` fires
/// after every change of state, for a view model to republish.
///
/// A folder share's feed is authorized by its member set, the member terminals the host
/// lists now (`folderMembers`), and the host checks that set on every fetch. `refresh` is
/// the only way to load a folder's rows, and it is scope first (`folderRefresh`): it lists
/// the folder's agents, applies that member set, and only then asks for the newest page,
/// which replaces the whole list. A refresh retires every reply asked before it (head or
/// older page, whatever its cursor); a listing that fails retires every held row and
/// leaves the error; a member-set change retires every held row at once (even if no reload
/// follows or the reload fails). An empty roster is never final: the next refresh lists
/// again.
@MainActor
public final class GuestGramFeed {
    public static let pageSize = 100

    /// Lists a folder share's live members (`agent.list`), for every folder refresh.
    public typealias FolderRosterSource = @MainActor (HerdrClient) async throws -> [GuestFolderMember]

    public private(set) var messages: [GuestGramMessage] = []
    public private(set) var hasMore = false
    /// A list answer (or failure) has been applied at least once.
    public private(set) var loaded = false
    /// Why the newest refresh failed; nil after one succeeds. An older page's failure is
    /// thrown by `loadMore` instead.
    public private(set) var lastError: Error?
    /// Why the last older page failed, until a page lands, the reader retries, or a refresh
    /// replaces the end of the list:
    /// state for a view with nothing else on screen to show it (the strict floor hides
    /// every row), as well as thrown by `loadMore`.
    public private(set) var pageError: Error?
    public var onChange: (() -> Void)?

    private var gate = AgentRosterLoadGate()
    private var loadingMore = false
    private var marks = GuestGramReadMarks()
    /// A folder share's feed: every refresh lists its roster first (`folderRefresh`).
    public private(set) var isFolder: Bool
    /// The folder's live members as last listed; nil until the first roster (or for an agent
    /// share). Their terminals are the feed's authorization scope; names are display only.
    public private(set) var folderMembers: [GuestFolderMember]?
    /// Bumped when the authorization scope changes and when a folder refresh starts; an
    /// answer asked under an older epoch is dropped.
    private var scopeEpoch = 0
    private let listFolderMembers: FolderRosterSource

    /// `listFolderMembers` defaults to the folder's `agent.list` (`GuestFolderMember.roster`).
    public init(folder: Bool = false, listFolderMembers: FolderRosterSource? = nil) {
        isFolder = folder
        self.listFolderMembers = listFolderMembers ?? { client in
            GuestFolderMember.roster(in: try await client.agentListing())
        }
    }

    public var unreadCount: Int { messages.filter(\.isUnread).count }

    /// The oldest held message timestamp, or nil when empty, computed without allocating.
    public var oldestUnixMs: UInt64? {
        messages.reduce(nil as UInt64?) { current, message in
            current.map { min($0, message.createdUnixMs) } ?? message.createdUnixMs
        }
    }

    /// The host says this share is a folder (its hello): from now on every refresh is scope
    /// first, and rows fetched without a roster go now.
    public func scopeToFolder() {
        guard !isFolder else { return }
        isFolder = true
        retireHeldRows()
    }

    /// Records a folder roster from a fresh listing. Returns true when the member set (by
    /// terminal) changed, including the first roster after rows were fetched without one: every
    /// held row is retired now and the caller reloads. A rename alone keeps the rows.
    @discardableResult
    public func applyFolderRoster(_ roster: [GuestFolderMember]) -> Bool {
        isFolder = true
        var seen = Set<String>()
        let members = roster.filter { !$0.target.isEmpty && seen.insert($0.target).inserted }
        let changed = folderMembers.map { Set($0.map(\.target)) } != seen
        guard changed || folderMembers != members else { return false }
        folderMembers = members
        if changed {
            retireHeldRows()
        } else {
            onChange?()
        }
        return changed
    }

    /// The scope changed: nothing held, or still out, was authorized under the new one.
    private func retireHeldRows(error: Error? = nil) {
        scopeEpoch += 1
        messages = []
        hasMore = false
        pageError = nil
        lastError = error
        loaded = error != nil
        onChange?()
    }

    /// Reloads the newest page. An agent share keeps older pages already scrolled in; a folder
    /// share's refresh is `folderRefresh` (see the type). Returns false when a newer refresh
    /// overtook this one, or the folder's scope changed while it was out; either way it
    /// applied nothing.
    @discardableResult
    public func refresh(client: HerdrClient) async -> Bool {
        if isFolder {
            let list = listFolderMembers
            return await folderRefresh(listAgents: { try await list(client) },
                                       fetchHead: { try await client.guestGramList(limit: Self.pageSize) })
        }
        let token = gate.begin()
        let epoch = scopeEpoch
        let askedReadStamp = marks.readStamp
        let result: Result<GuestGramPage, Error>
        do {
            result = .success(try await client.guestGramList(limit: Self.pageSize))
        } catch is CancellationError {
            return false
        } catch {
            result = .failure(error)
        }
        guard gate.accepts(token), scopeEpoch == epoch else { return false }
        switch result {
        case .success(let page):
            let head = readPreserved(page.messages, askedAt: askedReadStamp)
            let headIDs = Set(head.map(\.id))
            let older: [GuestGramMessage]
            if page.hasMore, let cursor = head.last?.id,
               let overlap = messages.firstIndex(where: { $0.id == cursor }) {
                older = messages[(overlap + 1)...].filter { !headIDs.contains($0.id) }
            } else {
                older = []
            }
            let end = messages.last?.id
            messages = head + older
            if older.isEmpty { hasMore = page.hasMore }
            lastError = nil
            // A successful list fetch proves the host is reachable, so clear any prior
            // mark-read failure backoff (preserving in-flight marks) so visible unread rows
            // retry immediately even when the refreshed list returns the exact same row IDs.
            marks.resetBackoff()
            // A failed older page stands (with Retry) while the list still ends where it was
            // asked; only a list whose end was replaced makes it moot.
            if messages.last?.id != end { pageError = nil }
        case .failure(let error):
            lastError = error
        }
        loaded = true
        onChange?()
        return true
    }

    /// A folder refresh, scope before rows. Starting it retires every head or older-page
    /// reply asked before it, whatever its cursor. Then `listAgents` (the folder's
    /// `agent.list`) sets the member set: a listing that fails retires every held row and
    /// records the error, and a changed set retires them too. Only then is the newest page
    /// asked for, and it replaces the list, retiring any older page asked while the refresh
    /// was out (older pages are paged again under this scope); if it fails, the rows the
    /// fresh roster still authorizes stay, with the error.
    private func folderRefresh(listAgents: @MainActor () async throws -> [GuestFolderMember],
                               fetchHead: @MainActor () async throws -> GuestGramPage) async -> Bool {
        let token = gate.begin()
        scopeEpoch += 1
        var epoch = scopeEpoch
        let roster: [GuestFolderMember]
        do {
            roster = try await listAgents()
        } catch is CancellationError {
            return false
        } catch {
            guard gate.accepts(token), scopeEpoch == epoch else { return false }
            retireHeldRows(error: error)
            return true
        }
        guard gate.accepts(token), scopeEpoch == epoch else { return false }
        applyFolderRoster(roster)
        epoch = scopeEpoch
        let askedReadStamp = marks.readStamp
        let result: Result<GuestGramPage, Error>
        do {
            result = .success(try await fetchHead())
        } catch is CancellationError {
            return false
        } catch {
            result = .failure(error)
        }
        guard gate.accepts(token), scopeEpoch == epoch else { return false }
        switch result {
        case .success(let page):
            scopeEpoch += 1
            messages = readPreserved(page.messages, askedAt: askedReadStamp)
            hasMore = page.hasMore
            lastError = nil
            pageError = nil
            marks.resetBackoff()
        case .failure(let error):
            lastError = error
        }
        loaded = true
        onChange?()
        return true
    }

    /// A newest page as shown: a read confirmed after the page was asked for stays read.
    private func readPreserved(_ page: [GuestGramMessage], askedAt askedReadStamp: Int) -> [GuestGramMessage] {
        let head = page.map { message -> GuestGramMessage in
            var message = message
            if marks.preservesRead(message.id, askedAt: askedReadStamp) { message.read = true }
            return message
        }
        marks.settleConfirmedReads(askedAt: askedReadStamp)
        return head
    }

    /// The next older page. Dropped if a refresh meanwhile replaced the message it was asked
    /// below (`applies`). A failure is
    /// THROWN rather than kept in `lastError`, for the caller to show where the reader asked
    /// for the page (the feed's top sentinel) with a retry, as the owner's inbox does; it is
    /// also kept in `pageError` until a page lands, the reader retries (`clearPageError`), or
    /// a refresh replaces the end of the list.
    public func loadMore(client: HerdrClient) async throws {
        guard hasMore, !loadingMore, let last = messages.last else { return }
        loadingMore = true
        defer { loadingMore = false }
        let cursor = last.id
        let epoch = scopeEpoch
        let askedReadStamp = marks.readStamp
        let page: GuestGramPage
        do {
            page = try await client.guestGramList(limit: Self.pageSize, beforeID: cursor)
        } catch {
            guard applies(cursor), scopeEpoch == epoch, !(error is CancellationError) else { return }
            pageError = error
            onChange?()
            throw error
        }
        guard applies(cursor), scopeEpoch == epoch else { return }
        let known = Set(messages.map(\.id))
        messages += page.messages.compactMap { message -> GuestGramMessage? in
            guard !known.contains(message.id) else { return nil }
            var message = message
            if marks.preservesRead(message.id, askedAt: askedReadStamp) { message.read = true }
            return message
        }
        hasMore = page.hasMore
        pageError = nil
        onChange?()
    }

    /// An older page's answer still belongs to the list: it ends at the page's cursor. A
    /// refresh that landed meanwhile and kept that end (the newest page unchanged, or older
    /// pages kept below it) leaves the page valid; one that replaced the end drops it.
    private func applies(_ cursor: String) -> Bool { messages.last?.id == cursor }

    /// The reader asked to retry the failed older page: the failure clears so the view's
    /// paging asks again (and keeps it again if that fails too).
    public func clearPageError() {
        guard pageError != nil else { return }
        pageError = nil
        onChange?()
    }

    /// Clears read-mark failure backoffs so shown unread Grams retry immediately on return,
    /// foreground, or manual refresh, while leaving any in-flight marks untouched.
    public func resetReadBackoff() {
        if marks.resetBackoff() {
            onChange?()
        }
    }

    /// Scheduling status for the given shown message IDs on this feed at `now`.
    public func readSchedule(for shown: [String], now: Date = Date()) -> GuestGramReadSchedule {
        guard !shown.isEmpty else { return .idle }
        let unread = unreadIDSet()
        return marks.schedule(unread: shown.filter(unread.contains), now: now)
    }

    /// Evaluates immediate send eligibility and earliest future retry deadline for `shown`
    /// message IDs on this feed at `now`.
    public func readDispatchPlan(for shown: [String], now: Date = Date()) -> (readyNow: Bool, earliestRetryAt: Date?) {
        guard !shown.isEmpty else { return (false, nil) }
        let unread = unreadIDSet()
        return marks.dispatchPlan(unread: shown.filter(unread.contains), now: now)
    }

    /// Summarizes pending shown-unread work and backoff eligibility for `shown` IDs on this
    /// feed, returning nil when every shown message is read or currently in flight.
    public func readWork(for shown: [String], grant: String) -> GuestGramReadWork.GrantWork? {
        guard !shown.isEmpty else { return nil }
        let unread = unreadIDSet()
        guard !unread.isEmpty else { return nil }
        let summary = marks.workSummary(unread: shown.filter(unread.contains))
        guard !summary.readyIDs.isEmpty || summary.earliestRetryAt != nil else { return nil }
        return GuestGramReadWork.GrantWork(
            grant: grant,
            readyIDs: summary.readyIDs,
            earliestRetryAt: summary.earliestRetryAt
        )
    }

    private func unreadIDSet() -> Set<String> {
        var unread = Set<String>()
        for message in messages where message.isUnread {
            unread.insert(message.id)
        }
        return unread
    }

    /// The guest is looking at the list: every unread Gram in it is now read, for this guest
    /// only. Flipped at once; restored if the host refuses, and then not re-sent until its
    /// backoff (`GuestGramReadMarks`) has passed.
    public func markAllRead(client: HerdrClient, now: Date? = nil) async {
        await markRead(messages.filter(\.isUnread).map(\.id), client: client, now: now)
    }

    /// Marks only `shown` read: what the combined inbox (#697) drew of this grant.
    public func markRead(_ shown: [String], client: HerdrClient, now: Date? = nil) async {
        let clock: @Sendable () -> Date = if let fixed = now { { fixed } } else { { Date() } }
        await markRead(shown, client: client, clock: clock)
    }

    /// Marks `shown` read using an injectable clock for both claim and failure-backoff timestamps.
    public func markRead(_ shown: [String], client: HerdrClient, clock: @Sendable () -> Date) async {
        let unread = Set(messages.filter(\.isUnread).map(\.id))
        let ids = marks.begin(unread: shown.filter(unread.contains), now: clock())
        guard !ids.isEmpty else { return }
        setRead(ids, true)
        do {
            try await client.guestGramMarkRead(ids: ids)
            marks.succeeded(ids)
        } catch {
            if error is CancellationError || Task.isCancelled {
                marks.cancel(ids)
            } else {
                marks.failed(ids, now: clock())
            }
            setRead(ids, false)
        }
    }

    private func setRead(_ ids: [String], _ read: Bool) {
        let set = Set(ids)
        for index in messages.indices where set.contains(messages[index].id) {
            messages[index].read = read
        }
        onChange?()
    }
}
