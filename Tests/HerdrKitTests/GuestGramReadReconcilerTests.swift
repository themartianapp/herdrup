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

        private let lock = NSLock()
        private var handlers: [String: [() -> String]] = [:]
        private var holdMethods: Set<String> = []
        private var waiting: [String: [CheckedContinuation<Void, Error>]] = [:]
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
                return waiting.removeValue(forKey: method) ?? []
            }
            for c in continuations { c.resume() }
        }

        var markReadCalls: Int { lock.withLock { markReadCount } }
        var listBeforeIDCalls: Int { lock.withLock { listBeforeIDCount } }
        var isHoldingMarkRead: Bool { lock.withLock { !(waiting["gram.mark_read"] ?? []).isEmpty } }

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
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        let alreadyReleased = lock.withLock { () -> Bool in
                            guard holdMethods.contains(method) else { return true }
                            waiting[method, default: []].append(continuation)
                            return false
                        }
                        if alreadyReleased {
                            continuation.resume()
                        }
                    }
                } onCancel: {
                    let cancelled = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                        waiting.removeValue(forKey: method) ?? []
                    }
                    for c in cancelled { c.resume(throwing: CancellationError()) }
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
        private let lock = NSLock()
        private var current: Date
        private var waiters: [(delay: TimeInterval, continuation: CheckedContinuation<Void, Error>)] = []

        init(_ start: Date) {
            self.current = start
        }

        var now: Date { lock.withLock { current } }

        func advance(by interval: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(interval) }
        }

        var pendingSleepCount: Int { lock.withLock { waiters.count } }

        func sleep(_ delay: TimeInterval) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    lock.withLock {
                        waiters.append((delay, continuation))
                    }
                }
            } onCancel: {
                let all = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
                    let list = waiters.map(\.continuation)
                    waiters.removeAll()
                    return list
                }
                for c in all { c.resume(throwing: CancellationError()) }
            }
        }

        func fireNextSleep() -> TimeInterval? {
            let entry = lock.withLock { () -> (TimeInterval, CheckedContinuation<Void, Error>)? in
                guard !waiters.isEmpty else { return nil }
                let first = waiters.removeFirst()
                current = current.addingTimeInterval(first.delay)
                return first
            }
            entry?.1.resume()
            return entry?.0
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

    // MARK: - F1: Paging never waits on a slow/suspended read receipt

    func testOnLandedStartsPagingImmediatelyWhileSlowMarkReadIsSuspended() async {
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

        var pagingStarted = false
        var pagingTask: Task<Void, Never>?

        reconciler.onLanded(
            isVisible: true,
            sentinelOnScreen: true,
            sources: { sources },
            loadOlder: {
                pagingStarted = true
                pagingTask = Task { @MainActor in
                    try? await GuestGramEarlier.load(sources)
                }
            }
        )

        let markHeld = await waitUntil { slowTransport.isHoldingMarkRead }
        XCTAssertTrue(markHeld, "slow share's mark_read should be in flight and suspended")

        let paged = await waitUntil { pagingStarted && healthyFeed.messages.map(\.id) == ["b2", "b1"] }
        XCTAssertTrue(paged, "healthy share's older page must load immediately while slow share's mark_read is still suspended")
        XCTAssertTrue(slowTransport.isHoldingMarkRead, "slow mark_read was still suspended when paging finished")

        slowTransport.release(method: "gram.mark_read")
        await pagingTask?.value
        let slowMarked = await waitUntil { slowFeed.unreadCount == 0 && reconciler.activeMarkCount == 0 }
        XCTAssertTrue(slowMarked)
    }

    func testMarkShownRunsAcrossGrantsConcurrently() async {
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

        let task = Task { @MainActor in
            await GuestGramReadReconciler.markShown(sources)
        }

        let fastCompletedWhileSlowHeld = await waitUntil {
            slowTransport.isHoldingMarkRead && fastTransport.markReadCalls == 1 && fastFeed.unreadCount == 0
        }
        XCTAssertTrue(fastCompletedWhileSlowHeld, "fast share's mark_read must complete while slow share's mark_read is still suspended")

        slowTransport.release(method: "gram.mark_read")
        await task.value
        XCTAssertEqual(slowFeed.unreadCount, 0)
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

    func testReadScheduleCoversIdleReadyNowBackoffAndCombine() {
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

        XCTAssertEqual(
            GuestGramReadSchedule.combine([.idle, .retryAt(due1 + 5), .retryAt(due1)]),
            .retryAt(due1)
        )
        XCTAssertEqual(
            GuestGramReadSchedule.combine([.retryAt(due1), .readyNow]),
            .readyNow
        )
        XCTAssertEqual(GuestGramReadSchedule.combine([.idle, .idle]), .idle)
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
}
