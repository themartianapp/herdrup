import Foundation

/// Coordinates non-blocking, view-lifecycle-owned read reconciliation for guest Gram feeds.
///
/// - Dispatches per-grant `gram.mark_read` calls concurrently so a slow or unreachable share
///   never stalls another healthy share's read receipts or older-history paging.
/// - Queries shown unread IDs and the merge safe floor directly without rebuilding or sorting
///   read history on every evaluation or timer wake.
/// - Schedules a single cancellable retry wake when shown unread messages are waiting out
///   backoff, so failed marks retry automatically once their cooldown expires while visible.
/// - On `stop()` (hidden tab, background, or view disappearance), cancels pending retry timers
///   and prevents new receipt sends while letting already-submitted in-flight receipts finish
///   and settle cleanly without rolling back confirmed host reads.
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

    /// Reconciles shown unread Grams for `sources` while visible; stops new sends and cancels
    /// pending retry timers if `isVisible` is false while letting already-submitted marks
    /// finish. Never blocks the caller on network RPCs.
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

    /// Stops reconciling new reads and cancels any scheduled retry timer, while letting
    /// already-submitted in-flight mark-read requests finish and settle cleanly. Call when
    /// the view becomes hidden (tab switch / background) or disappears.
    public func stop() {
        isActive = false
        sourcesProvider = nil
        cancelRetry()
    }

    private func evaluate() {
        guard isActive, let sources = sourcesProvider?() else {
            cancelRetry()
            return
        }
        let shownByGrant = GuestGramMerge.shownUnreadByGrant(sources: sources)
        guard !shownByGrant.isEmpty else {
            cancelRetry()
            return
        }
        let now = clock()
        var earliestRetry: Date?

        for source in sources {
            guard let shown = shownByGrant[source.grant], !shown.isEmpty else { continue }
            let plan = source.feed.readDispatchPlan(for: shown, now: now)
            if plan.readyNow {
                let token = UUID()
                let clock = self.clock
                activeMarks[token] = Task { @MainActor [weak self] in
                    defer { self?.finishMark(token) }
                    guard let self, self.isActive else { return }
                    await source.feed.markRead(shown, client: source.client, clock: clock)
                }
            }
            if let due = plan.earliestRetryAt {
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
