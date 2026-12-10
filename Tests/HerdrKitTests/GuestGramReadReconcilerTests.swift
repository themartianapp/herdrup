import Foundation
import XCTest
@testable import HerdrKit

@MainActor
final class GuestGramReadReconcilerTests: XCTestCase {

    /// Controllable transport that scripts replies by method and can hold a specific call
    /// suspended until released, so tests prove non-blocking concurrency without real timers.
    private final class ControllableTransport: HerdrTransport, @unchecked Sendable {
        struct RecordedCall: Sendable {
            let method: String
            let params: [String: String]
        }

        private struct HeldWaiter {
            let id: UUID
            let continuation: CheckedContinuation<Void, Error>
        }

        private let lock = NSLock()
        private var handlers: [String: [() -> String]] = [:]
        private var holdMethods: Set<String> = []
        private var waiting: [String: [HeldWaiter]] = [:]
        private var cancelledWaiterIDs: Set<UUID> = []
        private var recorded: [String] = []
        private var markReadCount = 0
        private var listBeforeIDCount = 0

        func enqueue(method: String, reply: String) {
            lock.withLock {
                handlers[method, default: []].append({ reply })
            }
        }

        func hold(method: String) {
            lock.withLock { _ = holdMethods.insert(method) }
        }

        func release(method: String) {
            let continuations = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                holdMethods.remove(method)
                return (waiting.removeValue(forKey: method) ?? []).map(\.continuation)
            }
            for c in continuations { c.resume() }
        }

        var markReadCalls: Int { lock.withLock { markReadCount } }
        var listBeforeIDCalls: Int { lock.withLock { listBeforeIDCount } }
        var isHoldingMarkRead: Bool { isHolding(method: "gram.mark_read") }
        func isHolding(method: String) -> Bool { lock.withLock { !(waiting[method] ?? []).isEmpty } }

        func roundTrip(_ requestLine: String) async throws -> String {
            let obj = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            let reqID = obj?["id"] as? String ?? "x"
            let method = obj?["method"] as? String ?? ""
            let params = obj?["params"] as? [String: Any] ?? [:]

            let shouldHold = lock.withLock { () -> Bool in
                recorded.append(method)
                if method == "gram.mark_read" { markReadCount += 1 }
                if method == "gram.list", params["before_id"] != nil { listBeforeIDCount += 1 }
                return holdMethods.contains(method)
            }

            if shouldHold {
                try Task.checkCancellation()
                let waiterID = UUID()
                defer {
                    lock.withLock { _ = cancelledWaiterIDs.remove(waiterID) }
                }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        let outcome: Int = lock.withLock {
                            if cancelledWaiterIDs.remove(waiterID) != nil || Task.isCancelled {
                                return 2
                            }
                            guard holdMethods.contains(method) else { return 1 }
                            waiting[method, default: []].append(HeldWaiter(id: waiterID, continuation: continuation))
                            return 0
                        }
                        if outcome == 1 {
                            continuation.resume()
                        } else if outcome == 2 {
                            continuation.resume(throwing: CancellationError())
                        }
                    }
                } onCancel: {
                    let cancelled: CheckedContinuation<Void, Error>? = lock.withLock {
                        guard var list = waiting[method],
                              let index = list.firstIndex(where: { $0.id == waiterID }) else {
                            cancelledWaiterIDs.insert(waiterID)
                            return nil
                        }
                        let waiter = list.remove(at: index)
                        if list.isEmpty {
                            waiting.removeValue(forKey: method)
                        } else {
                            waiting[method] = list
                        }
                        return waiter.continuation
                    }
                    cancelled?.resume(throwing: CancellationError())
                }
            }

            let replyTemplate: String = lock.withLock {
                guard var list = handlers[method], !list.isEmpty else {
                    return #"{"id":"$ID","result":{"type":"ok"}}"#
                }
                let next = list.removeFirst()
                handlers[method] = list
                return next()
            }
            return replyTemplate.replacingOccurrences(of: "$ID", with: reqID)
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private final class VirtualClock: @unchecked Sendable {
        private struct Waiter {
            let id: UUID
            let delay: TimeInterval
            let continuation: CheckedContinuation<Void, Error>
        }

        private let lock = NSLock()
        private var current: Date
        private var waiters: [Waiter] = []
        private var cancelledIDs: Set<UUID> = []

        init(_ start: Date) {
            self.current = start
        }

        var now: Date { lock.withLock { current } }

        func advance(by interval: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(interval) }
        }

        var pendingSleepCount: Int { lock.withLock { waiters.count } }

        func sleep(_ delay: TimeInterval) async throws {
            try Task.checkCancellation()
            let id = UUID()
            defer {
                lock.withLock { _ = cancelledIDs.remove(id) }
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let shouldCancelImmediately = lock.withLock { () -> Bool in
                        if cancelledIDs.remove(id) != nil || Task.isCancelled {
                            return true
                        }
                        waiters.append(Waiter(id: id, delay: delay, continuation: continuation))
                        return false
                    }
                    if shouldCancelImmediately {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                let cancelled: CheckedContinuation<Void, Error>? = lock.withLock {
                    if let index = waiters.firstIndex(where: { $0.id == id }) {
                        return waiters.remove(at: index).continuation
                    }
                    cancelledIDs.insert(id)
                    return nil
                }
                cancelled?.resume(throwing: CancellationError())
            }
        }

        func fireNextSleep() -> TimeInterval? {
            let entry = lock.withLock { () -> Waiter? in
                guard !waiters.isEmpty else { return nil }
                let first = waiters.removeFirst()
                current = current.addingTimeInterval(first.delay)
                return first
            }
            entry?.continuation.resume()
            return entry?.delay
        }
    }

    private static func page(_ messages: [(id: String, ts: UInt64, read: Bool)], hasMore: Bool = false) -> String {
        let items = messages.map { m in
            #"{"id":"\#(m.id)","direction":"agent_to_owner","from":"agent","text":"\#(m.id)","created_unix_ms":\#(m.ts),"read":\#(m.read)}"#
        }
        return #"{"id":"$ID","result":{"type":"guest_gram_list","has_more":\#(hasMore),"messages":[\#(items.joined(separator: ","))]}}"#
    }

    private static let failureReply = #"{"id":"$ID","error":{"code":"internal","message":"transient"}}"#
    private static let okReply = #"{"id":"$ID","result":{"type":"ok"}}"#

    private func waitUntil(timeoutMs: Int = 500, _ condition: @MainActor () -> Bool) async -> Bool {
        let steps = max(1, timeoutMs / 5)
        for _ in 0..<steps {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    // MARK: - Paging never waits on a slow/suspended read receipt

    func testReconcileDoesNotBlockConcurrentPagingWhileSlowMarkReadIsSuspended() async {
        let slowTransport = ControllableTransport()
        slowTransport.enqueue(method: "gram.list", reply: Self.page([("a1", 2_000, false)], hasMore: false))
        slowTransport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        slowTransport.hold(method: "gram.mark_read")

        let healthyTransport = ControllableTransport()
        healthyTransport.enqueue(method: "gram.list", reply: Self.page([("b2", 1_900, true)], hasMore: true))
        healthyTransport.enqueue(method: "gram.list", reply: Self.page([("b1", 1_800, true)], hasMore: false))

        let slowClient = HerdrClient(transport: slowTransport)
        let healthyClient = HerdrClient(transport: healthyTransport)
        let slowFeed = GuestGramFeed()
        let healthyFeed = GuestGramFeed()

        await slowFeed.refresh(client: slowClient)
        await healthyFeed.refresh(client: healthyClient)

        let sources = [
            GuestGramEarlier.Source(grant: "slow", feed: slowFeed, client: slowClient),
            GuestGramEarlier.Source(grant: "healthy", feed: healthyFeed, client: healthyClient),
        ]

        let reconciler = GuestGramReadReconciler()
        defer { reconciler.stop() }

        // Mirror GuestGramView's landing callback: reconcileRead() and loadOlder() are separate
        // synchronous calls so paging never awaits any read receipt.
        reconciler.reconcile(isVisible: true) { sources }
        let pagingTask = Task { @MainActor in
            try? await GuestGramEarlier.load(sources)
        }

        let markHeld = await waitUntil { slowTransport.isHoldingMarkRead }
        XCTAssertTrue(markHeld, "slow share's mark_read should be in flight and suspended")

        let paged = await waitUntil { healthyFeed.messages.map(\.id) == ["b2", "b1"] }
        XCTAssertTrue(paged, "healthy share's older page must load immediately while slow share's mark_read is still suspended")
        XCTAssertTrue(slowTransport.isHoldingMarkRead, "slow mark_read was still suspended when paging finished")

        slowTransport.release(method: "gram.mark_read")
        await pagingTask.value
        let slowMarked = await waitUntil { slowFeed.unreadCount == 0 && reconciler.activeMarkCount == 0 }
        XCTAssertTrue(slowMarked)
    }

    func testReconcileRunsAcrossGrantsConcurrently() async {
        let slowTransport = ControllableTransport()
        slowTransport.enqueue(method: "gram.list", reply: Self.page([("a1", 2_000, false)]))
        slowTransport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        slowTransport.hold(method: "gram.mark_read")

        let fastTransport = ControllableTransport()
        fastTransport.enqueue(method: "gram.list", reply: Self.page([("b1", 2_000, false)]))
        fastTransport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let slowClient = HerdrClient(transport: slowTransport)
        let fastClient = HerdrClient(transport: fastTransport)
        let slowFeed = GuestGramFeed()
        let fastFeed = GuestGramFeed()

        await slowFeed.refresh(client: slowClient)
        await fastFeed.refresh(client: fastClient)

        let sources = [
            GuestGramEarlier.Source(grant: "slow", feed: slowFeed, client: slowClient),
            GuestGramEarlier.Source(grant: "fast", feed: fastFeed, client: fastClient),
        ]

        let reconciler = GuestGramReadReconciler()
        defer { reconciler.stop() }
        reconciler.reconcile(isVisible: true) { sources }

        let fastCompletedWhileSlowHeld = await waitUntil {
            slowTransport.isHoldingMarkRead && fastTransport.markReadCalls == 1 && fastFeed.unreadCount == 0
        }
        XCTAssertTrue(fastCompletedWhileSlowHeld, "fast share's mark_read must complete while slow share's mark_read is still suspended")

        slowTransport.release(method: "gram.mark_read")
        let slowSettled = await waitUntil { slowFeed.unreadCount == 0 && reconciler.activeMarkCount == 0 }
        XCTAssertTrue(slowSettled)
    }

    // MARK: - F2a: Failed mark -> same-ID successful refresh retries immediately

    func testFailedMarkThenSameIDSuccessfulRefreshImmediatelyRetries() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.failureReply)
        // Connection recovers (failed refresh then successful refresh with exact same row IDs):
        transport.enqueue(method: "gram.list", reply: Self.failureReply)
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 10_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )
        defer { reconciler.stop() }

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        @MainActor func currentSources() -> [GuestGramEarlier.Source] { [source] }
        // Mirror GuestGramInbox.revision -> GuestGramConversation.onChange -> reconcileRead().
        feed.onChange = { [weak reconciler] in
            reconciler?.reconcile(isVisible: true) { currentSources() }
        }

        await feed.refresh(client: client)

        // First mark_read fails and rolls m1 back to unread.
        let firstFailed = await waitUntil { transport.markReadCalls == 1 && feed.unreadCount == 1 && reconciler.activeMarkCount == 0 }
        XCTAssertTrue(firstFailed)

        // Failed refresh sets lastError, then recovery refresh returns the EXACT same row IDs ["m1"].
        clock.advance(by: 1) // Still well inside the 5s backoff window.
        await feed.refresh(client: client)
        XCTAssertNotNil(feed.lastError)
        await feed.refresh(client: client)
        XCTAssertNil(feed.lastError)
        XCTAssertEqual(feed.messages.map(\.id), ["m1"])

        // Must immediately retry marking m1 read even though row IDs did not change and backoff hasn't expired.
        let retried = await waitUntil { transport.markReadCalls == 2 && feed.unreadCount == 0 }
        XCTAssertTrue(retried, "same-ID successful refresh must immediately retry failed mark_read")
        XCTAssertFalse(reconciler.hasPendingRetry, "pending retry timer must be cleared after success")
    }

    func testFailedMarkThenSameIDSuccessfulRefreshWithoutPriorRefreshErrorRetriesImmediately() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.failureReply)
        // No refresh failed (lastError stays nil), then a push/ambient refresh returns exact same row IDs:
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 15_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )
        defer { reconciler.stop() }

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        feed.onChange = { [weak reconciler] in
            reconciler?.reconcile(isVisible: true) { [source] }
        }

        await feed.refresh(client: client)
        let firstFailed = await waitUntil { transport.markReadCalls == 1 && feed.unreadCount == 1 && reconciler.hasPendingRetry }
        XCTAssertTrue(firstFailed)
        XCTAssertNil(feed.lastError)

        clock.advance(by: 1)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.messages.map(\.id), ["m1"])

        let retried = await waitUntil { transport.markReadCalls == 2 && feed.unreadCount == 0 }
        XCTAssertTrue(retried, "same-ID successful refresh must immediately retry even when no prior refresh failed")
        XCTAssertFalse(reconciler.hasPendingRetry)
    }

    func testHiddenViewDoesNotMarkOrScheduleRetry() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 25_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )
        defer { reconciler.stop() }

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        await feed.refresh(client: client)

        reconciler.reconcile(isVisible: false) { [source] }
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(transport.markReadCalls, 0)
        XCTAssertEqual(feed.unreadCount, 1)
        XCTAssertFalse(reconciler.hasPendingRetry)
    }

    // MARK: - F2b: Failed mark -> cooldown expires while visible -> retries automatically

    func testFailedMarkRetriesAutomaticallyWhenCooldownExpiresWhileVisible() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.failureReply)
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 20_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )
        defer { reconciler.stop() }

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        feed.onChange = { [weak reconciler] in
            reconciler?.reconcile(isVisible: true) { [source] }
        }

        await feed.refresh(client: client)

        // Wait for first attempt to fail and arm the cooldown retry timer.
        let armed = await waitUntil {
            transport.markReadCalls == 1 && feed.unreadCount == 1 && reconciler.hasPendingRetry && clock.pendingSleepCount == 1
        }
        XCTAssertTrue(armed, "failed mark_read while visible must arm a backoff retry wake")

        // Cooldown expires without any refresh, scroll, or tab change.
        let slept = clock.fireNextSleep()
        XCTAssertEqual(slept ?? -1, GuestGramReadMarks.initialBackoff, accuracy: 0.05)

        let retried = await waitUntil { transport.markReadCalls == 2 && feed.unreadCount == 0 }
        XCTAssertTrue(retried, "expiring cooldown must automatically retry and mark m1 read")
        XCTAssertFalse(reconciler.hasPendingRetry)
    }

    // MARK: - Lifecycle & Schedule Invariants

    func testStopCancelsPendingRetryAndPreventsPostDisappearMarks() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.failureReply)
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 30_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        feed.onChange = { [weak reconciler] in
            reconciler?.reconcile(isVisible: true) { [source] }
        }

        await feed.refresh(client: client)
        let armed = await waitUntil {
            transport.markReadCalls == 1 && reconciler.hasPendingRetry && clock.pendingSleepCount == 1
        }
        XCTAssertTrue(armed)

        // View disappears: stop must cancel the pending retry timer.
        reconciler.stop()
        XCTAssertFalse(reconciler.hasPendingRetry)
        XCTAssertEqual(reconciler.activeMarkCount, 0)

        // Advancing clock after stop must not trigger any retry.
        clock.advance(by: GuestGramReadMarks.initialBackoff + 1)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(transport.markReadCalls, 1)
        XCTAssertEqual(feed.unreadCount, 1)
    }

    func testReadScheduleCoversIdleReadyNowAndBackoff() {
        var marks = GuestGramReadMarks()
        let t0 = Date(timeIntervalSince1970: 40_000)

        XCTAssertEqual(marks.schedule(unread: [], now: t0), .idle)
        XCTAssertEqual(marks.schedule(unread: ["m1"], now: t0), .readyNow)

        XCTAssertEqual(marks.begin(unread: ["m1"], now: t0), ["m1"])
        XCTAssertEqual(marks.schedule(unread: ["m1"], now: t0), .idle, "in-flight IDs are idle")
        XCTAssertEqual(marks.schedule(unread: ["m1", "m2"], now: t0), .readyNow, "another eligible ID is readyNow")

        marks.failed(["m1"], now: t0)
        let due1 = t0.addingTimeInterval(GuestGramReadMarks.initialBackoff)
        XCTAssertEqual(marks.schedule(unread: ["m1"], now: t0 + 1), .retryAt(due1))
        XCTAssertEqual(marks.schedule(unread: ["m1"], now: due1), .readyNow)

        let plan = marks.dispatchPlan(unread: ["m1", "m2"], now: t0 + 1)
        XCTAssertTrue(plan.readyNow)
        XCTAssertEqual(plan.earliestRetryAt, due1)
    }

    func testCancelledMarkReadReleasesInFlightWithoutBackoffEscalation() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        transport.hold(method: "gram.mark_read")

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let t0 = Date(timeIntervalSince1970: 50_000)

        await feed.refresh(client: client)
        let task = Task { @MainActor in
            await feed.markRead(["m1"], client: client, now: t0)
        }
        let held = await waitUntil { transport.isHoldingMarkRead }
        XCTAssertTrue(held)

        task.cancel()
        await task.value

        XCTAssertEqual(feed.unreadCount, 1, "cancelled mark_read restores unread")
        XCTAssertEqual(feed.readSchedule(for: ["m1"], now: t0), .readyNow, "cancellation must not impose failure backoff")

        transport.release(method: "gram.mark_read")
        await feed.markRead(["m1"], client: client, now: t0)
        XCTAssertEqual(feed.unreadCount, 0)
    }

    // MARK: - Post-merge review regressions (F1 & F2)

    /// F1 (P1): hiding Gram (`stop()`) while a submitted read receipt is already in flight
    /// must let that receipt finish and settle instead of cancelling it and rolling the local
    /// unread badge back to 1 while the host already committed `read = true`.
    func testStopLetsSubmittedMarkReadFinishWithoutRollingBackLocalUnread() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        transport.hold(method: "gram.mark_read")

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 60_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.unreadCount, 1)

        reconciler.reconcile(isVisible: true) { [source] }
        let held = await waitUntil { transport.isHoldingMarkRead && feed.unreadCount == 0 }
        XCTAssertTrue(held, "submitted mark_read should be in flight with optimistic read=true")

        // User switches away from Gram while the already-submitted receipt reply is in flight.
        reconciler.stop()
        XCTAssertFalse(reconciler.hasPendingRetry)

        // Host finishes answering the already-submitted receipt.
        transport.release(method: "gram.mark_read")
        let settled = await waitUntil { reconciler.activeMarkCount == 0 }
        XCTAssertTrue(settled)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(feed.unreadCount, 0, "already-submitted receipt must settle read=true instead of rolling back on hide")
        XCTAssertEqual(transport.markReadCalls, 1, "must not resend a second receipt")
        XCTAssertFalse(reconciler.hasPendingRetry, "hidden reconciler must not arm any retry timer")
    }

    /// F2 (P2 #1185): an older `gram.list` started BEFORE a receipt was confirmed must not
    /// revert that confirmed row back to unread or trigger a duplicate `gram.mark_read` when
    /// its stale reply arrives after confirmation.
    func testOlderListReplyStartedBeforeConfirmedMarkReadDoesNotRevertOrResend() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        // Second list starts BEFORE mark_read confirms and returns stale read=false:
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 70_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )
        defer { reconciler.stop() }

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        await feed.refresh(client: client)
        XCTAssertEqual(feed.unreadCount, 1)

        // Start an older gram.list BEFORE mark_read confirms and hold its stale reply in flight.
        transport.hold(method: "gram.list")
        let olderList = Task { await feed.refresh(client: client) }
        let listHeld = await waitUntil { transport.isHolding(method: "gram.list") }
        XCTAssertTrue(listHeld, "older gram.list should be in flight")

        // Wire onChange -> reconcile just like GuestGramConversation does.
        feed.onChange = { [weak reconciler] in
            reconciler?.reconcile(isVisible: true) { [source] }
        }

        // Confirm mark_read while the older list is still in flight.
        reconciler.reconcile(isVisible: true) { [source] }
        let confirmed = await waitUntil {
            transport.markReadCalls == 1 && feed.unreadCount == 0 && reconciler.activeMarkCount == 0
        }
        XCTAssertTrue(confirmed, "mark_read should commit and clear in-flight before older list returns")

        // Now the older list reply lands with stale read=false.
        transport.release(method: "gram.list")
        let applied = await olderList.value
        XCTAssertTrue(applied)
        try? await Task.sleep(nanoseconds: 30_000_000)

        XCTAssertEqual(feed.unreadCount, 0, "older list reply started before confirmation must not revert m1 to unread")
        XCTAssertEqual(transport.markReadCalls, 1, "must not resend a confirmed read receipt")
    }

    /// F1 (failure while hidden): if a submitted receipt fails AFTER `stop()`, it rolls back
    /// locally without arming a retry timer or sending any new receipt while hidden.
    func testFailedSubmittedMarkReadAfterStopDoesNotArmRetryWhileHidden() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.failureReply)
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)
        transport.hold(method: "gram.mark_read")

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let clock = VirtualClock(Date(timeIntervalSince1970: 80_000))
        let reconciler = GuestGramReadReconciler(
            clock: { clock.now },
            sleep: { delay in try await clock.sleep(delay) }
        )

        let source = GuestGramEarlier.Source(grant: "g1", feed: feed, client: client)
        await feed.refresh(client: client)

        reconciler.reconcile(isVisible: true) { [source] }
        let held = await waitUntil { transport.isHoldingMarkRead }
        XCTAssertTrue(held)

        reconciler.stop()
        transport.release(method: "gram.mark_read")
        let settled = await waitUntil { reconciler.activeMarkCount == 0 && feed.unreadCount == 1 }
        XCTAssertTrue(settled)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertFalse(reconciler.hasPendingRetry, "failed receipt settling while hidden must not arm a retry timer")
        XCTAssertEqual(clock.pendingSleepCount, 0)
        XCTAssertEqual(transport.markReadCalls, 1, "must not send any retry while hidden")
    }

    /// F5: `GuestGramReadWork` changes only on unread arrivals, failed-mark rollbacks, and
    /// backoff clears — NOT on unrelated refresh errors or optimistic flips to empty.
    func testReadWorkTracksUnreadEligibilityChangesOnly() async {
        let transport = ControllableTransport()
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.failureReply)
        transport.enqueue(method: "gram.list", reply: Self.failureReply)
        transport.enqueue(method: "gram.list", reply: Self.page([("m1", 2_000, false)]))
        transport.enqueue(method: "gram.mark_read", reply: Self.okReply)

        let client = HerdrClient(transport: transport)
        let feed = GuestGramFeed()
        let t0 = Date(timeIntervalSince1970: 90_000)

        func work() -> GuestGramReadWork {
            let merge = GuestGramMerge(lanes: [feed.lane(grant: "g1")])
            let shown = merge.shownUnreadByGrant["g1"] ?? []
            return GuestGramReadWork(grants: feed.readWork(for: shown, grant: "g1").map { [$0] } ?? [])
        }

        XCTAssertTrue(work().isEmpty)
        await feed.refresh(client: client)
        let initialWork = work()
        XCTAssertEqual(initialWork.grants.count, 1)
        XCTAssertEqual(initialWork.grants[0].readyIDs, ["m1"])
        XCTAssertNil(initialWork.grants[0].earliestRetryAt)

        // Failed mark puts m1 into backoff: work changes to carry earliestRetryAt.
        await feed.markRead(["m1"], client: client, now: t0)
        let backoffWork = work()
        XCTAssertNotEqual(backoffWork, initialWork)
        XCTAssertEqual(backoffWork.grants.count, 1)
        XCTAssertEqual(backoffWork.grants[0].readyIDs, [])
        XCTAssertEqual(backoffWork.grants[0].earliestRetryAt, t0.addingTimeInterval(GuestGramReadMarks.initialBackoff))

        // An unrelated refresh failure (lastError changes) must NOT alter readWork.
        await feed.refresh(client: client)
        XCTAssertNotNil(feed.lastError)
        XCTAssertEqual(work(), backoffWork, "refresh error must not churn readWork")

        // A same-ID successful refresh clears backoff: readWork flips back to readyIDs=["m1"].
        await feed.refresh(client: client)
        XCTAssertNil(feed.lastError)
        XCTAssertEqual(work(), initialWork, "same-ID refresh clearing backoff must update readWork")

        // Marking read clears work cleanly.
        await feed.markRead(["m1"], client: client, now: t0 + 1)
        XCTAssertTrue(work().isEmpty)
    }

    /// F6: cancelling one VirtualClock waiter cancels ONLY that waiter (never a replacement
    /// waiter) and pre-cancelled tasks throw immediately without stranding.
    func testVirtualClockCancelsOnlyItsOwnWaiterAndHandlesPreCancellation() async {
        let clock = VirtualClock(Date(timeIntervalSince1970: 100_000))

        // Pre-cancelled task must throw CancellationError immediately without hanging.
        let preCancelled = Task {
            try await withTaskCancellationHandler {
                try await clock.sleep(10)
            } onCancel: {}
        }
        preCancelled.cancel()
        do {
            try await preCancelled.value
            XCTFail("expected CancellationError for pre-cancelled sleep")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // Two concurrent waiters: cancelling the first must leave the second intact.
        let waiter1 = Task { try await clock.sleep(5) }
        let waiter2 = Task { try await clock.sleep(10) }
        let bothWaiting = await waitUntil { clock.pendingSleepCount == 2 }
        XCTAssertTrue(bothWaiting)

        waiter1.cancel()
        do {
            try await waiter1.value
            XCTFail("waiter1 should have been cancelled")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(clock.pendingSleepCount, 1, "cancelling waiter1 must not cancel waiter2")
        let firedDelay = clock.fireNextSleep()
        XCTAssertEqual(firedDelay, 10)
        do {
            try await waiter2.value
        } catch {
            XCTFail("waiter2 should complete normally: \(error)")
        }
        XCTAssertEqual(clock.pendingSleepCount, 0)
    }
}
