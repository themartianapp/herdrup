import Foundation

/// Coordinates non-blocking, view-lifecycle-owned read reconciliation for guest Gram feeds.
///
/// Replaces ad-hoc `Task { await inbox.markShown(selection) }` calls keyed only on row-ID
/// list changes:
/// - Dispatches per-grant `gram.mark_read` calls concurrently so a slow or unreachable share
///   never stalls another healthy share's read receipts or older-history paging (`onLanded`).
/// - Drives reconciliation from eligible shown unread work (`GuestGramReadSchedule`) rather
///   than row-ID list changes alone, so a successful refresh returning the exact same row IDs
///   after a failed mark retries immediately.
/// - Schedules a single cancellable retry wake when shown unread messages are waiting out
///   backoff, so failed marks retry automatically once their cooldown expires while visible.
/// - Cancels all active mark tasks and any pending retry timer cleanly on `stop()` (hidden
///   tab, background, or view disappearance), while never cancelling in-flight marks when a
///   refresh or optimistic read flip updates the feed.
@MainActor
public final class GuestGramReadReconciler {
    private var activeMarks: [UUID: Task<Void, Never>] = [:]
    private var retryTask: Task<Void, Never>?
    private var scheduledRetryAt: Date?
    private var isActive = false
    private var sourcesProvider: (@MainActor () -> [GuestGramEarlier.Source])?

    private let clock: @Sendable () -> Date
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        clock: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in
            let clamped = max(0, delay)
            let nanos = UInt64(min(clamped, 3600) * 1_000_000_000)
            try await Task.sleep(nanoseconds: nanos)
        }
    ) {
        self.clock = clock
        self.sleep = sleep
    }

    /// True while a backoff retry timer is currently armed.
    public var hasPendingRetry: Bool { retryTask != nil }

    /// The number of currently active mark-read tasks owned by this reconciler.
    public var activeMarkCount: Int { activeMarks.count }

    /// Marks shown unread Grams across all `sources` concurrently, so one slow share never
    /// blocks another healthy share's read receipt.
    public static func markShown(
        _ sources: [GuestGramEarlier.Source],
        clock: @escaping @Sendable () -> Date = { Date() }
    ) async {
        guard !Task.isCancelled else { return }
        let merge = GuestGramMerge(lanes: sources.map { $0.feed.lane(grant: $0.grant) })
        let shownByGrant = merge.shownUnreadByGrant
        let work: [(GuestGramEarlier.Source, [String])] = sources.compactMap { source in
            guard let shown = shownByGrant[source.grant], !shown.isEmpty else { return nil }
            return (source, shown)
        }
        guard !work.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for (source, shown) in work {
                group.addTask { @MainActor in
                    guard !Task.isCancelled else { return }
                    await source.feed.markRead(shown, client: source.client, clock: clock)
                }
            }
        }
    }

    /// Reconciles shown unread Grams for `sources` while visible; stops and cancels all
    /// owned tasks if `isVisible` is false. Never blocks the caller on network RPCs.
    public func reconcile(
        isVisible: Bool,
        sources: @escaping @MainActor () -> [GuestGramEarlier.Source]
    ) {
        guard isVisible else {
            stop()
            return
        }
        isActive = true
        sourcesProvider = sources
        evaluate()
    }

    /// Handles initial feed landing (`WindowedBottomFeed.onLanded`): kicks off read
    /// reconciliation independently (if visible) and starts older-history paging immediately
    /// (if the sentinel is on screen) without awaiting any read receipt.
    public func onLanded(
        isVisible: Bool,
        sentinelOnScreen: Bool,
        sources: @escaping @MainActor () -> [GuestGramEarlier.Source],
        loadOlder: @MainActor () -> Void
    ) {
        if isVisible {
            reconcile(isVisible: true, sources: sources)
        }
        if sentinelOnScreen {
            loadOlder()
        }
    }

    /// Cancels all in-flight mark tasks and any scheduled retry timer. Call when the view
    /// becomes hidden (tab switch / background) or disappears.
    public func stop() {
        isActive = false
        sourcesProvider = nil
        cancelRetry()
        for task in activeMarks.values {
            task.cancel()
        }
        activeMarks.removeAll()
    }

    private func evaluate() {
        guard isActive, let sources = sourcesProvider?() else {
            cancelRetry()
            return
        }
        let merge = GuestGramMerge(lanes: sources.map { $0.feed.lane(grant: $0.grant) })
        let shownByGrant = merge.shownUnreadByGrant
        let now = clock()
        var earliestRetry: Date?

        for source in sources {
            guard let shown = shownByGrant[source.grant], !shown.isEmpty else { continue }
            switch source.feed.readSchedule(for: shown, now: now) {
            case .idle:
                continue
            case .readyNow:
                let token = UUID()
                let clock = self.clock
                activeMarks[token] = Task { @MainActor [weak self] in
                    defer { self?.finishMark(token) }
                    guard !Task.isCancelled else { return }
                    await source.feed.markRead(shown, client: source.client, clock: clock)
                }
            case .retryAt(let due):
                earliestRetry = earliestRetry.map { min($0, due) } ?? due
            }
        }

        scheduleRetry(at: earliestRetry, now: now)
    }

    private func finishMark(_ token: UUID) {
        activeMarks.removeValue(forKey: token)
        guard isActive else { return }
        evaluate()
    }

    private func scheduleRetry(at targetDate: Date?, now: Date) {
        guard let targetDate else {
            cancelRetry()
            return
        }
        if retryTask != nil, scheduledRetryAt == targetDate {
            return
        }
        cancelRetry()
        scheduledRetryAt = targetDate
        let rawDelay = targetDate.timeIntervalSince(now)
        let delay = rawDelay > 0 ? max(rawDelay, 0.01) : 0
        let sleep = self.sleep
        retryTask = Task { @MainActor [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isActive else { return }
            self.retryTask = nil
            self.scheduledRetryAt = nil
            self.evaluate()
        }
    }

    private func cancelRetry() {
        retryTask?.cancel()
        retryTask = nil
        scheduledRetryAt = nil
    }
}
