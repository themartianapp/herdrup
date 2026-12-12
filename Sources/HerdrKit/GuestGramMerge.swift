import Foundation

// One Gram inbox across every agent shared with a guest (herdrup#697, design 3B). Each
// grant's `gram.list` pages on its own (`GuestGramFeed`); this merges what the grants hold
// into one feed on the client, with no host change. The rules are shared with the desktop and
// web guests so all three show the same feed:
//
// 1. Order: `created_unix_ms` ascending, ties by message id (byte-wise), then by grant.
// 2. Identity: (grant, id); ids are not unique across hosts.
// 3. Paging: a cursor per grant (its last held message in the host's order). The SAFE FLOOR
//    is the newest of the oldest-held timestamps among grants that still have older pages,
//    and only messages STRICTLY NEWER than it show. The floor's own millisecond waits:
//    herdr orders equal timestamps by its store, not by id, so a page that ends inside one
//    millisecond may still be missing messages of that millisecond with any id. Older ones
//    stay held but hidden. "Earlier" pages the grants whose oldest held timestamp is at the
//    floor or newer. A grant with no more pages stops counting toward the floor; when all
//    are exhausted, everything shows.
// 4. A grant whose first answer hasn't landed is unknown, not exhausted: nothing shows (or
//    is marked read, or paged) until every grant's first answer or failure is in.
// 5. Unread: the sum of the per-grant counts; reading the feed marks, per grant, only that
//    grant's shown messages.
// 6. A reply goes to its message's grant; a new message defaults to the grant of the newest
//    incoming message, else the first grant.

/// One grant's held Gram: what its feed has fetched, newest first in the host's order, and
/// whether older pages remain. `loaded` is false until the grant's first answer (or failure)
/// lands: until then nothing is known about its range.
public struct GuestGramLane: Sendable, Equatable {
    public let grant: String
    public var messages: [GuestGramMessage]
    public var hasMore: Bool
    public var loaded: Bool

    public init(grant: String, messages: [GuestGramMessage], hasMore: Bool, loaded: Bool = true) {
        self.grant = grant
        self.messages = messages
        self.hasMore = hasMore
        self.loaded = loaded
    }

    /// The oldest held timestamp; nil when nothing is held.
    public var oldestUnixMs: UInt64? { messages.map(\.createdUnixMs).min() }
    /// The per-grant cursor, `gram.list`'s `before_id`: the last held message in the host's
    /// order (the host breaks equal timestamps by its store order, not by id).
    public var cursor: String? { messages.last?.id }
    public var unreadCount: Int { messages.filter(\.isUnread).count }
    /// The newest held message, for the inbox row's preview and time.
    public var newest: GuestGramMessage? {
        messages.max { GuestGramMerge.precedes(($0.createdUnixMs, $0.id, grant), ($1.createdUnixMs, $1.id, grant)) }
    }
}

/// One message in the merged feed, keyed by its grant and id.
public struct GuestGramMergedItem: Identifiable, Sendable, Equatable {
    public struct Key: Hashable, Sendable {
        public let grant: String
        public let messageID: String
    }

    public let grant: String
    public let message: GuestGramMessage

    public var key: Key { Key(grant: grant, messageID: message.id) }
    /// Unique across grants, for SwiftUI and accessibility.
    public var id: String { "\(grant)/\(message.id)" }
}

/// The merged feed of the guest's grants: a pure value over the lanes.
public struct GuestGramMerge: Sendable, Equatable {
    /// Shown messages, oldest first (newest last).
    public let items: [GuestGramMergedItem]
    /// The safe floor: only messages strictly newer show. Nil when no loaded grant has
    /// older pages (everything shows, unless `pending`).
    public let floorUnixMs: UInt64?
    /// A grant's first answer hasn't landed: nothing shows yet.
    public let pending: Bool
    /// The grants "Earlier" should page next; empty when the feed is complete.
    public let grantsToPage: [String]
    /// Held messages hidden below the floor.
    public let hiddenCount: Int
    /// The grants in the caller's order, for the default target.
    public let grants: [String]
    private let unreadByGrant: [String: Int]

    public init(lanes: [GuestGramLane]) {
        grants = lanes.map(\.grant)
        let pending = lanes.contains { !$0.loaded }
        self.pending = pending
        // A paging grant holding nothing hides everything until it holds something.
        let paging = lanes.filter { $0.loaded && $0.hasMore }
        let floor: UInt64? = paging.isEmpty ? nil : paging.map { $0.oldestUnixMs ?? .max }.max()
        var all: [GuestGramMergedItem] = []
        var seen = Set<GuestGramMergedItem.Key>()
        for lane in lanes {
            for message in lane.messages {
                let item = GuestGramMergedItem(grant: lane.grant, message: message)
                if seen.insert(item.key).inserted { all.append(item) }
            }
        }
        all.sort { Self.precedes(($0.message.createdUnixMs, $0.message.id, $0.grant),
                                 ($1.message.createdUnixMs, $1.message.id, $1.grant)) }
        let shown: [GuestGramMergedItem]
        if pending {
            shown = []
        } else if let floor {
            shown = all.filter { $0.message.createdUnixMs > floor }
        } else {
            shown = all
        }
        items = shown
        floorUnixMs = floor
        hiddenCount = all.count - shown.count
        grantsToPage = pending ? [] : floor.map { floor in
            paging.filter { ($0.oldestUnixMs ?? .max) >= floor }.map(\.grant)
        } ?? []
        unreadByGrant = Dictionary(lanes.map { ($0.grant, $0.unreadCount) }, uniquingKeysWith: +)
    }

    /// Older messages remain to show ("Earlier").
    public var hasMore: Bool { !grantsToPage.isEmpty }

    /// Byte-wise order on (time, id, grant).
    static func precedes(_ a: (UInt64, String, String), _ b: (UInt64, String, String)) -> Bool {
        if a.0 != b.0 { return a.0 < b.0 }
        let ida = Array(a.1.utf8), idb = Array(b.1.utf8)
        if ida != idb { return ida.lexicographicallyPrecedes(idb) }
        return Array(a.2.utf8).lexicographicallyPrecedes(Array(b.2.utf8))
    }

    /// The "All agents" count: the sum of every grant's unread count.
    public var unreadCount: Int { unreadByGrant.values.reduce(0, +) }
    public func unreadCount(grant: String) -> Int { unreadByGrant[grant] ?? 0 }

    /// What reading the merged feed marks: per grant, the unread ids actually shown.
    public var shownUnreadByGrant: [String: [String]] {
        var result: [String: [String]] = [:]
        for item in items where item.message.isUnread { result[item.grant, default: []].append(item.message.id) }
        return result
    }

    /// Computes shown unread message IDs per grant directly from `sources` without copying
    /// or sorting read history. Uses the same pending-grant and safe-floor rules as
    /// `GuestGramMerge.init(lanes:)`.
    @MainActor
    public static func shownUnreadByGrant(sources: [GuestGramEarlier.Source]) -> [String: [String]] {
        guard !sources.contains(where: { !$0.feed.loaded }) else { return [:] }
        var floor: UInt64?
        for source in sources where source.feed.hasMore {
            let oldest = source.feed.oldestUnixMs ?? .max
            floor = floor.map { max($0, oldest) } ?? oldest
        }
        var result: [String: [String]] = [:]
        var seenByGrant: [String: Set<String>] = [:]
        for source in sources {
            var seen = seenByGrant[source.grant] ?? []
            var ids: [String] = []
            for message in source.feed.messages where message.isUnread {
                if let floor, message.createdUnixMs <= floor { continue }
                if seen.insert(message.id).inserted {
                    ids.append(message.id)
                }
            }
            if !ids.isEmpty {
                seenByGrant[source.grant] = seen
                result[source.grant, default: []].append(contentsOf: ids)
            }
        }
        return result
    }

    /// A reply goes to the grant of the message it answers.
    public func replyTarget(for itemID: GuestGramMergedItem.ID) -> String? {
        items.first { $0.id == itemID }?.grant
    }

    /// A new message's default target: the grant of the newest incoming message, else the
    /// first grant.
    public var defaultTarget: String? {
        items.last(where: \.message.isFromAgent)?.grant ?? grants.first
    }

    /// The composer's recipient: the reader's explicit pick while it is still one of this
    /// merge's grants (a share whose owner turned Gram off has left them), else the default.
    public func target(choosing explicit: String?) -> String? {
        if let explicit, grants.contains(explicit) { return explicit }
        return defaultTarget
    }
}

/// One "Earlier" across a merge's grants (herdrup#730). Pages the grants at the safe floor;
/// when a successful round shows nothing new (a run of older messages at the floor's own
/// millisecond), it pages again, until the shown range grows, history is exhausted, a page
/// fails (thrown, and kept in that feed's `pageError`), or nothing lands at all (an answer a
/// concurrent refresh made moot: the caller may ask again).
@MainActor
public enum GuestGramEarlier {
    public struct Source: Sendable {
        public let grant: String
        public let feed: GuestGramFeed
        public let client: HerdrClient

        public init(grant: String, feed: GuestGramFeed, client: HerdrClient) {
            self.grant = grant
            self.feed = feed
            self.client = client
        }
    }

    public static func load(_ sources: [Source]) async throws {
        func merge() -> GuestGramMerge {
            GuestGramMerge(lanes: sources.map { $0.feed.lane(grant: $0.grant) })
        }
        var current = merge()
        let shown = current.items.count
        while current.hasMore, !Task.isCancelled {
            let held = sources.map(\.feed.messages.count)
            for grant in current.grantsToPage {
                guard let source = sources.first(where: { $0.grant == grant }) else { continue }
                try await source.feed.loadMore(client: source.client)
            }
            current = merge()
            // Shown more, or nothing landed this round: done (the caller decides whether to
            // ask again). A round that landed messages but showed none pages on.
            if current.items.count > shown || sources.map(\.feed.messages.count) == held { return }
        }
    }
}

extension GuestGramFeed {
    /// What this grant's feed holds, for `GuestGramMerge`.
    public func lane(grant: String) -> GuestGramLane {
        GuestGramLane(grant: grant, messages: messages, hasMore: hasMore, loaded: loaded)
    }
}

extension GuestAccess {
    /// What the guest's Gram calls each share's agent, unique across all of them. A name
    /// held once stays bare. Within a group sharing a name, a label that still collides gains
    /// one more part at a time: the owner and machine ("enyo-ui · Jerry · Studio"), then the
    /// terminal ("… · w2-4"; host-local, so never without the machine), then the host id's
    /// first 6 characters, then the grant's guest id.
    public static func recipientLabels(_ shares: [GuestAccess]) -> [GuestAccess.ID: String] {
        func label(_ share: GuestAccess, level: Int) -> String {
            let scopeID = share.folderID ?? share.agentTarget
            let parts = [share.displayTitle, share.ownerName, share.machineLabel, scopeID,
                         String(share.endpoint.hostID.prefix(6)), share.guestID]
            let count = [1, 3, 4, 5, 6][min(level, 4)]
            return parts.prefix(count).joined(separator: " · ")
        }
        var labels: [GuestAccess.ID: String] = [:]
        for (_, group) in Dictionary(grouping: shares, by: \.displayTitle) {
            var levels = [GuestAccess.ID: Int](uniqueKeysWithValues: group.map { ($0.id, 0) })
            for _ in 0..<5 {
                let current = group.map { ($0, label($0, level: levels[$0.id] ?? 0)) }
                var counts: [String: Int] = [:]
                for (_, text) in current { counts[text, default: 0] += 1 }
                let colliding = current.filter { counts[$0.1, default: 0] > 1 }
                if colliding.isEmpty { break }
                for (share, _) in colliding { levels[share.id, default: 0] += 1 }
            }
            for share in group { labels[share.id] = label(share, level: levels[share.id] ?? 0) }
        }
        return labels
    }
}
