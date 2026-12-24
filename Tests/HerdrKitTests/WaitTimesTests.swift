import XCTest
@testable import HerdrKit

final class WaitTimesTests: XCTestCase {

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: TimeInterval = 100
        var now: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return value
        }
        func advance(ms: Double) {
            lock.lock(); value += ms / 1000; lock.unlock()
        }
    }

    private func makeRecorder(capacity: Int = WaitTimesRecorder.ringCapacity) -> (WaitTimesRecorder, FakeClock) {
        let clock = FakeClock()
        return (WaitTimesRecorder(clock: { clock.now }, capacity: capacity), clock)
    }

    func testNormalSendRecordsAcceptedAndShown() throws {
        let (recorder, clock) = makeRecorder()
        XCTAssertTrue(recorder.report().isEmpty)

        recorder.sendStarted(id: "send-1")
        clock.advance(ms: 120)
        recorder.sendAccepted(id: "send-1")
        clock.advance(ms: 280)
        recorder.sendShown(id: "send-1")

        let report = recorder.report()
        XCTAssertFalse(report.isEmpty)
        XCTAssertEqual(report.failedSends, 0)
        let accepted = try XCTUnwrap(report.sendAccepted)
        XCTAssertEqual(accepted.count, 1)
        XCTAssertEqual(accepted.median, 120, accuracy: 0.001)
        XCTAssertEqual(accepted.p95, 120, accuracy: 0.001)
        XCTAssertEqual(accepted.max, 120, accuracy: 0.001)

        let shown = try XCTUnwrap(report.sendShown)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.median, 400, accuracy: 0.001)
        XCTAssertEqual(shown.p95, 400, accuracy: 0.001)
        XCTAssertEqual(shown.max, 400, accuracy: 0.001)

        let lines = report.plainLines()
        XCTAssertEqual(lines, [
            "Send accepted (1): 120 ms median, 120 ms 95%, 120 ms slowest",
            "Send shown (1): 400 ms median, 400 ms 95%, 400 ms slowest",
            "Chat open, cached: no data",
            "Chat open, server: no data",
            "0 sends failed, 0 chats left before loading",
        ])
    }

    func testFailedSendCountsAsFailedAndNeverAsDuration() {
        let (recorder, clock) = makeRecorder()

        recorder.sendStarted(id: "send-fail")
        clock.advance(ms: 250)
        recorder.sendFailed(id: "send-fail")
        // Repeated failure or late callbacks must be ignored.
        recorder.sendFailed(id: "send-fail")
        clock.advance(ms: 50)
        recorder.sendAccepted(id: "send-fail")
        recorder.sendShown(id: "send-fail")

        let report = recorder.report()
        XCTAssertFalse(report.isEmpty)
        XCTAssertEqual(report.failedSends, 1)
        XCTAssertNil(report.sendAccepted)
        XCTAssertNil(report.sendShown)
        XCTAssertEqual(report.plainLines().last, "1 send failed, 0 chats left before loading")
    }

    func testTwoSendsInFlightFinishingOutOfOrder() throws {
        let (recorder, clock) = makeRecorder()

        recorder.sendStarted(id: "first")       // t = 0
        clock.advance(ms: 100)
        recorder.sendStarted(id: "second")      // t = 100
        clock.advance(ms: 50)
        // Second is shown even before accepted (e.g. fast SSE event), and finishes before first.
        recorder.sendShown(id: "second")        // 50 ms
        clock.advance(ms: 30)
        recorder.sendAccepted(id: "second")     // 80 ms
        clock.advance(ms: 120)
        recorder.sendAccepted(id: "first")      // 300 ms
        clock.advance(ms: 150)
        recorder.sendShown(id: "first")         // 450 ms

        let report = recorder.report()
        let accepted = try XCTUnwrap(report.sendAccepted)
        XCTAssertEqual(accepted.count, 2)
        XCTAssertEqual(accepted.median, 80, accuracy: 0.001)
        XCTAssertEqual(accepted.max, 300, accuracy: 0.001)

        let shown = try XCTUnwrap(report.sendShown)
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(shown.median, 50, accuracy: 0.001)
        XCTAssertEqual(shown.max, 450, accuracy: 0.001)
    }

    func testChatOpenCachedServerAndLeftBeforeLoading() throws {
        let (recorder, clock) = makeRecorder()

        // Cached open
        let cached = recorder.chatOpenStarted()
        clock.advance(ms: 4)
        recorder.chatOpenLoaded(cached, cached: true)

        // Server open
        let server = recorder.chatOpenStarted()
        clock.advance(ms: 310)
        recorder.chatOpenLoaded(server, cached: false)

        // Left before loading
        let abandoned = recorder.chatOpenStarted()
        clock.advance(ms: 500)
        recorder.chatOpenLeft(abandoned)
        // Late load or duplicate leave must not record a duration or double-count.
        recorder.chatOpenLeft(abandoned)
        clock.advance(ms: 100)
        recorder.chatOpenLoaded(abandoned, cached: false)

        let report = recorder.report()
        let cachedStats = try XCTUnwrap(report.chatOpenCached)
        XCTAssertEqual(cachedStats.count, 1)
        XCTAssertEqual(cachedStats.median, 4, accuracy: 0.001)

        let serverStats = try XCTUnwrap(report.chatOpenServer)
        XCTAssertEqual(serverStats.count, 1)
        XCTAssertEqual(serverStats.median, 310, accuracy: 0.001)

        XCTAssertEqual(report.leftBeforeLoad, 1)
        XCTAssertEqual(report.plainLines().last, "0 sends failed, 1 chat left before loading")
    }

    func testBoundedBufferOverwritesOldestSamplesAndResetClearsAll() throws {
        let (recorder, clock) = makeRecorder(capacity: 20)

        // Push 25 samples: 1000 ms (first 5, to be overwritten), then 10..290 ms (20 samples).
        for i in 0..<5 {
            let id = "old-\(i)"
            recorder.sendStarted(id: id)
            clock.advance(ms: 1000)
            recorder.sendAccepted(id: id)
            recorder.sendShown(id: id)
        }
        for i in 1...20 {
            let id = "new-\(i)"
            recorder.sendStarted(id: id)
            clock.advance(ms: Double(i * 10))
            recorder.sendAccepted(id: id)
            recorder.sendShown(id: id)
        }

        let report = recorder.report()
        let accepted = try XCTUnwrap(report.sendAccepted)
        XCTAssertEqual(accepted.count, 20)
        // Remaining values are 10, 20, ..., 200 ms.
        XCTAssertEqual(accepted.median, 100, accuracy: 0.001)
        XCTAssertEqual(accepted.p95, 190, accuracy: 0.001)
        XCTAssertEqual(accepted.max, 200, accuracy: 0.001)

        recorder.reset()
        XCTAssertTrue(recorder.report().isEmpty)
        XCTAssertEqual(recorder.reportText(), "Waiting\n  No waits measured yet.")
    }

    func testSendRefusedByStoreWithoutWrapperCountsAsFailed() {
        let (recorder, clock) = makeRecorder()
        var outbox = TranscriptOutbox()
        var tracker = ChatSendWaitTracker()

        let id = outbox.stage(text: "hello", author: .guest(name: "Alex"), entries: [], sessionID: nil, baselineReady: false)
        recorder.sendStarted(id: id)
        for event in tracker.sync(outgoing: outbox.messages, matchedOutgoingIDs: outbox.matchedOutgoingIDs) {
            recorder.record(event)
        }

        // Simulate TranscriptStore.prepareOutgoing marking .notDelivered directly (bypassing ChatModel.updateOutgoing).
        clock.advance(ms: 180)
        outbox.update(id, state: .notDelivered("Chat could not load. Retry or use Terminal."))
        for event in tracker.sync(outgoing: outbox.messages, matchedOutgoingIDs: outbox.matchedOutgoingIDs) {
            recorder.record(event)
        }
        // Repeated syncs must not double-count the same failure.
        for event in tracker.sync(outgoing: outbox.messages, matchedOutgoingIDs: outbox.matchedOutgoingIDs) {
            recorder.record(event)
        }

        let report = recorder.report()
        XCTAssertEqual(report.failedSends, 1)
        XCTAssertNil(report.sendAccepted)
        XCTAssertNil(report.sendShown)
    }

    func testOwnerPromptAcceptedOnServerReturnOnceForWrittenToPtyFastMatchAndCancelledProbe() throws {
        let (recorder, clock) = makeRecorder()
        var outbox = TranscriptOutbox()
        var tracker = ChatSendWaitTracker()

        func syncTracker() {
            for event in tracker.sync(outgoing: outbox.messages, matchedOutgoingIDs: outbox.matchedOutgoingIDs) {
                recorder.record(event)
            }
        }

        // 1. written_to_pty returns at 100 ms; later probe confirms .submitted at 500 ms.
        let id1 = outbox.stage(text: "first", author: .owner, entries: [], sessionID: "s1")
        recorder.sendStarted(id: id1)
        syncTracker()

        clock.advance(ms: 100)
        if let event = tracker.notePromptCallSucceeded(id: id1, delivery: .writtenToPty) {
            recorder.record(event)
        }
        outbox.update(id1, state: .unconfirmed)
        syncTracker()

        clock.advance(ms: 400)
        outbox.update(id1, state: .submitted)
        syncTracker()

        // 2. Transcript match arrives before agent.prompt returns (and probe sees .alreadyMatched).
        let id2 = outbox.stage(text: "second", author: .owner, entries: [], sessionID: "s1")
        recorder.sendStarted(id: id2)
        syncTracker()

        clock.advance(ms: 50)
        outbox.reconcile([TranscriptEntry(id: "u2", tsMs: 2, kind: .user(text: "second", author: .owner))], sessionID: "s1")
        syncTracker()

        clock.advance(ms: 50)
        if let event = tracker.notePromptCallSucceeded(id: id2, delivery: .writtenToPty) {
            recorder.record(event)
        }

        // 3. Second send cancels verification so .submitted never arrives for id3.
        let id3 = outbox.stage(text: "third", author: .owner, entries: [], sessionID: "s1")
        recorder.sendStarted(id: id3)
        syncTracker()

        clock.advance(ms: 120)
        if let event = tracker.notePromptCallSucceeded(id: id3, delivery: .writtenToPty) {
            recorder.record(event)
        }
        outbox.update(id3, state: .unconfirmed)
        syncTracker()

        let report = recorder.report()
        let accepted = try XCTUnwrap(report.sendAccepted)
        XCTAssertEqual(accepted.count, 3)
        XCTAssertEqual(accepted.median, 100, accuracy: 0.001)
        XCTAssertEqual(accepted.max, 120, accuracy: 0.001)

        let shown = try XCTUnwrap(report.sendShown)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown.median, 50, accuracy: 0.001)
    }

    func testUnsupportedTranscriptCancelsOpenWithoutLeftBeforeLoadOrZeroMsCachedOpen() {
        let (recorder, clock) = makeRecorder()
        var tracker = ChatOpenWaitTracker()

        let startAction = tracker.noteVisible(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: false, isShowingCached: false, hasError: false))
        XCTAssertEqual(startAction, .start)
        tracker.setOpenToken(recorder.chatOpenStarted())

        clock.advance(ms: 80)
        let cancelAction = tracker.sync(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: false, isShowingCached: false, hasError: true),
            isShowingCached: false,
            unsupported: true)
        if case .cancel(let token) = cancelAction {
            recorder.chatOpenCancelled(token)
        } else {
            XCTFail("Expected .cancel on unsupported transcript, got \(String(describing: cancelAction))")
        }

        // Page unmounts ChatView on unsupported: noteLeft() must not increment leftBeforeLoad.
        XCTAssertNil(tracker.noteLeft())

        // Recovery loop loads the snapshot while unmounted; remounting ChatView must not record a 0 ms cached open.
        let remountAction = tracker.noteVisible(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: true, isShowingCached: false, hasError: false))
        XCTAssertNil(remountAction)

        let report = recorder.report()
        XCTAssertTrue(report.isEmpty)
        XCTAssertEqual(report.leftBeforeLoad, 0)
        XCTAssertNil(report.chatOpenCached)
        XCTAssertNil(report.chatOpenServer)
    }

    func testChatOpenWaitsForRealTranscriptAndSkipsInMemoryReshows() throws {
        let (recorder, clock) = makeRecorder()
        var tracker = ChatOpenWaitTracker()

        XCTAssertEqual(
            tracker.noteVisible(
                transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: false, isShowingCached: false, hasError: false)),
            .start)
        tracker.setOpenToken(recorder.chatOpenStarted())

        // Staged outgoing bubble or topic suggestion makes rows non-empty, but no transcript snapshot yet.
        clock.advance(ms: 50)
        XCTAssertNil(tracker.sync(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: false, isShowingCached: false, hasError: false),
            isShowingCached: false,
            unsupported: false))
        XCTAssertNil(recorder.report().chatOpenServer)

        // Real server snapshot arrives at 300 ms.
        clock.advance(ms: 250)
        let serverAction = tracker.sync(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: true, isShowingCached: false, hasError: false),
            isShowingCached: false,
            unsupported: false)
        if case .loaded(let token, let cached) = serverAction {
            XCTAssertFalse(cached)
            recorder.chatOpenLoaded(token, cached: cached)
        } else {
            XCTFail("Expected .loaded(cached: false), got \(String(describing: serverAction))")
        }

        // Purely in-memory tab switch / return must record nothing.
        XCTAssertNil(tracker.noteLeft())
        XCTAssertNil(tracker.noteVisible(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: true, isShowingCached: false, hasError: false)))

        // Real disk-cache load on a fresh chat open still records chatOpenCached.
        var cachedTracker = ChatOpenWaitTracker()
        XCTAssertEqual(
            cachedTracker.noteVisible(
                transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: false, isShowingCached: false, hasError: false)),
            .start)
        cachedTracker.setOpenToken(recorder.chatOpenStarted())
        clock.advance(ms: 15)
        let cachedAction = cachedTracker.sync(
            transcriptLoaded: ChatOpenWaitTracker.hasLoadedTranscript(hasSnapshot: false, isShowingCached: true, hasError: false),
            isShowingCached: true,
            unsupported: false)
        if case .loaded(let token, let cached) = cachedAction {
            XCTAssertTrue(cached)
            recorder.chatOpenLoaded(token, cached: cached)
        } else {
            XCTFail("Expected .loaded(cached: true), got \(String(describing: cachedAction))")
        }

        let report = recorder.report()
        let serverStats = try XCTUnwrap(report.chatOpenServer)
        XCTAssertEqual(serverStats.count, 1)
        XCTAssertEqual(serverStats.median, 300, accuracy: 0.001)

        let cachedStats = try XCTUnwrap(report.chatOpenCached)
        XCTAssertEqual(cachedStats.count, 1)
        XCTAssertEqual(cachedStats.median, 15, accuracy: 0.001)
    }
}
