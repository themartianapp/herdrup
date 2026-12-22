import Foundation

/// Tracks in-flight and recently-failed `gram.mark_read` calls for visible owner-Gram rows.
///
/// Replaces the bare `Set<String>` in `GramView`, which swallowed errors on the assumption
/// that a later poll would re-surface the row — even though `onGeometryChange` only fires on
/// visibility transitions and `load()` never swept visible unread rows. With this tracker:
/// - In-flight IDs are never double-sent while a request is running.
/// - Transient failures (e.g. waking from background while SSH reconnects) enter a short
///   per-ID cooldown so rapid geometry/poll events do not hammer the daemon, then become
///   eligible again on the next poll, landing, or bottom-reached sweep.
/// - `resetBackoff()` clears failure cooldowns on tab return, foreground, manual refresh,
///   or poll recovery so visible unread rows retry at once while keeping in-flight IDs safe.
public struct GramReadTracker: Sendable, Equatable {
    /// Minimum wait after a failed `gram.mark_read` before the same row is retried
    /// automatically. Shorter than the 6 s poll interval so the very next healthy poll
    /// reconciles a transient failure.
    public static let defaultRetryCooldown: TimeInterval = 3

    private let retryCooldown: TimeInterval
    private var inFlight: Set<String> = []
    private var failedAt: [String: Date] = [:]

    public init(retryCooldown: TimeInterval = defaultRetryCooldown) {
        self.retryCooldown = max(0, retryCooldown)
    }

    /// Whether a `gram.mark_read` request is currently in flight for `id`.
    public func isInFlight(_ id: String) -> Bool {
        inFlight.contains(id)
    }

    /// Whether `id` may be marked read at `now`: not already in flight, and either never
    /// failed or past its retry cooldown.
    public func canAttempt(_ id: String, now: Date = Date()) -> Bool {
        guard !inFlight.contains(id) else { return false }
        if let failed = failedAt[id] {
            return now.timeIntervalSince(failed) >= retryCooldown
        }
        return true
    }

    /// Claims `id` as in flight at `now`. Returns `false` if already in flight or still
    /// inside its failure cooldown.
    @discardableResult
    public mutating func begin(_ id: String, now: Date = Date()) -> Bool {
        guard canAttempt(id, now: now) else { return false }
        inFlight.insert(id)
        return true
    }

    /// Claims `id` as in flight unconditionally (ignoring any failure cooldown), for explicit
    /// user-driven passes like "Read all". Returns `false` only if `id` is already in flight.
    @discardableResult
    public mutating func beginForced(_ id: String) -> Bool {
        inFlight.insert(id).inserted
    }

    /// Records a confirmed `gram.mark_read` for `id`, clearing both in-flight and failure state.
    public mutating func succeeded(_ id: String) {
        inFlight.remove(id)
        failedAt.removeValue(forKey: id)
    }

    /// Records a failed `gram.mark_read` for `id` at `now`, releasing in-flight and starting
    /// the retry cooldown.
    public mutating func failed(_ id: String, now: Date = Date()) {
        inFlight.remove(id)
        failedAt[id] = now
    }

    /// Clears recorded failure cooldowns (on tab return, foreground, manual refresh, or
    /// reconnect recovery) so visible unread rows retry immediately, while preserving
    /// currently in-flight IDs.
    public mutating func resetBackoff() {
        failedAt.removeAll()
    }

    /// Returns the unread messages currently visible on screen (`visibleIDs`) that are
    /// eligible to be marked read at `now`, preserving `messages` order and de-duping IDs.
    public func dueForMarkRead(
        visibleIDs: Set<String>,
        messages: [GramMessage],
        now: Date = Date()
    ) -> [GramMessage] {
        guard !visibleIDs.isEmpty else { return [] }
        var seen = Set<String>()
        return messages.filter { message in
            message.isUnread
                && visibleIDs.contains(message.id)
                && canAttempt(message.id, now: now)
                && seen.insert(message.id).inserted
        }
    }

    /// Whether automatic visibility-based read marking is permitted for the current feed state.
    /// Enforces #1311's guarantees: the feed must have landed, the Gram tab must be active and
    /// mounted, Saved must not be showing, and an active search filter must never mark rows read.
    public static func canAutoMarkRead(
        didInitialScroll: Bool,
        isTabActive: Bool,
        mountsChat: Bool,
        showingSaved: Bool,
        isSearching: Bool
    ) -> Bool {
        didInitialScroll && isTabActive && mountsChat && !showingSaved && !isSearching
    }

    /// Whether a feed tip change represents a newer arrival (including same-millisecond
    /// arrivals with a distinct message ID) that should trigger bottom-follow / new-messages
    /// handling.
    public static func isNewerTip(
        oldID: String?,
        oldUnixMs: UInt64?,
        newID: String,
        newUnixMs: UInt64
    ) -> Bool {
        guard newID != oldID else { return false }
        return newUnixMs >= (oldUnixMs ?? 0)
    }

    /// Whether a new tip arrival should keep the feed pinned at the bottom (via a bounded
    /// settle scroll) rather than showing the "New messages" pill. True when the reader is
    /// already at the bottom, a previous arrival's bottom-follow settle is still in flight,
    /// or the arrival is an optimistic post the owner just sent.
    public static func shouldFollowNewTip(
        atBottom: Bool,
        followingBottom: Bool,
        isPendingPost: Bool
    ) -> Bool {
        atBottom || followingBottom || isPendingPost
    }

    /// Shortest remaining failure cooldown among unread messages currently visible on screen
    /// (`visibleIDs`) that are not already in flight, or `nil` when no visible unread message
    /// is waiting on a retry cooldown. Returns `0` when a failed visible message is already
    /// past its cooldown and ready to retry immediately.
    public func nextRetryDelay(
        visibleIDs: Set<String>,
        messages: [GramMessage],
        now: Date = Date()
    ) -> TimeInterval? {
        guard !visibleIDs.isEmpty, !failedAt.isEmpty else { return nil }
        var shortest: TimeInterval?
        for message in messages where message.isUnread && visibleIDs.contains(message.id) {
            guard !inFlight.contains(message.id), let failed = failedAt[message.id] else { continue }
            let remaining = max(0, retryCooldown - now.timeIntervalSince(failed))
            if let current = shortest {
                if remaining < current { shortest = remaining }
            } else {
                shortest = remaining
            }
        }
        return shortest
    }
}

/// Tracks the active mount generation of a feed that shares visibility/landing state across
/// SwiftUI remounts (e.g., compact/regular transitions, tab switches, or empty/loaded swaps).
///
/// When SwiftUI overlaps an outgoing mount's `onDisappear` with an incoming mount's `onAppear`,
/// the outgoing mount holds a stale token; checking `isCurrent(_:)` / `endMount(_:)` before
/// clearing shared state (`landed`, `initialScrollIssued`, `rows`, `atBottom`, `followHold`)
/// prevents a stale teardown from clobbering the live feed and permanently blocking automatic
/// read marking.
public struct FeedMountTracker: Sendable, Equatable {
    public private(set) var current: UInt64 = 0

    public init() {}

    /// Claims ownership for a newly appearing feed mount and returns its unique non-zero token.
    public mutating func beginMount() -> UInt64 {
        current &+= 1
        if current == 0 { current = 1 }
        return current
    }

    /// Whether `token` still owns the shared feed state (no newer mount has appeared and this
    /// mount has not ended).
    public func isCurrent(_ token: UInt64) -> Bool {
        token != 0 && token == current
    }

    /// Releases ownership if `token` is still current. Returns `true` when the caller should
    /// reset shared feed state, and `false` when a newer mount has already taken ownership.
    @discardableResult
    public mutating func endMount(_ token: UInt64) -> Bool {
        guard isCurrent(token) else { return false }
        current &+= 1
        if current == 0 { current = 1 }
        return true
    }
}
