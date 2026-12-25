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

    /// The server's answer counts once: a later check, or one after the message was shown, adds
    /// nothing, and a failure after acceptance is not a failed send.
    func testASendIsAcceptedOnceAtTheFirstAnswer() throws {
        let (recorder, clock) = makeRecorder()
        for shownFirst in [false, true] {
            let id = "send-\(shownFirst)"
            recorder.sendStarted(id: id)
            clock.advance(ms: 100)
            if shownFirst { recorder.sendShown(id: id) }
            recorder.sendAccepted(id: id)
            clock.advance(ms: 400)
            recorder.sendAccepted(id: id)
            recorder.sendFailed(id: id)
        }
        let report = recorder.report()
        let accepted = try XCTUnwrap(report.sendAccepted)
        XCTAssertEqual(accepted.count, 2)
        XCTAssertEqual(accepted.max, 100, accuracy: 0.001)
        XCTAssertEqual(report.failedSends, 0)
    }

    func testAnOpenEndsWhenTheTranscriptItselfIsThere() throws {
        let (recorder, clock) = makeRecorder()
        for cached in [false, true] {
            var tracker = ChatOpenWaitTracker(recorder: recorder)
            tracker.noteVisible(loaded: false)
            clock.advance(ms: 200)
            // A staged message changes the store, not the transcript.
            tracker.update(loaded: false, cached: false, unsupported: false)
            XCTAssertEqual(recorder.report().chatOpenServer?.count, cached ? 1 : nil)
            clock.advance(ms: 100)
            tracker.update(loaded: true, cached: cached, unsupported: false)
            tracker.update(loaded: true, cached: false, unsupported: false)
            tracker.noteLeft()
        }
        let report = recorder.report()
        XCTAssertEqual(try XCTUnwrap(report.chatOpenServer).count, 1)
        XCTAssertEqual(try XCTUnwrap(report.chatOpenServer).median, 300, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(report.chatOpenCached).count, 1)
        XCTAssertEqual(report.leftBeforeLoad, 0)
    }

    /// Coming back to a chat whose transcript is still there is no wait, also after a failed poll.
    func testReturningToALoadedChatRecordsNothing() {
        let (recorder, clock) = makeRecorder()
        var tracker = ChatOpenWaitTracker(recorder: recorder)
        for _ in 0..<3 {
            tracker.noteVisible(loaded: true)
            clock.advance(ms: 9_000)
            tracker.update(loaded: true, cached: false, unsupported: false)
            tracker.noteLeft()
        }
        XCTAssertTrue(recorder.report().isEmpty)
    }

    /// A chat drawn from a kept disk page whose first live refresh fails still has that page
    /// on screen, so returning to it must not count as a new open or as left before loading.
    @MainActor
    func testReturningToCachedChatAfterFailedRefreshRecordsNothing() async throws {
        let (recorder, clock) = makeRecorder()
        var tracker = ChatOpenWaitTracker(recorder: recorder)
        let store = TranscriptStore(target: "agent-1")

        tracker.noteVisible(loaded: store.hasLoadedTranscript)
        clock.advance(ms: 5)
        let cachedPage = try JSONDecoder().decode(
            AgentTranscriptPage.self,
            from: Data(#"{"session_id":"s1","entries":[{"id":"e1","ts_ms":1,"kind":"reply","text":"hi","final":true}],"before":null,"after":"a1"}"#.utf8)
        )
        store.showCached(cachedPage)
        XCTAssertTrue(store.isShowingCached)
        XCTAssertTrue(store.hasLoadedTranscript)
        tracker.update(loaded: store.hasLoadedTranscript, cached: store.isShowingCached, unsupported: false)

        // First live refresh fails: isShowingCached clears, but the cached page stays on screen.
        let client = HerdrClient(transport: RecordingTransport { _, _ in
            throw TransportError.requestTimedOut(host: "test")
        })
        let reloaded = await store.reload(client: client)
        XCTAssertFalse(reloaded)
        XCTAssertFalse(store.isShowingCached)
        XCTAssertFalse(store.hasSnapshot)
        XCTAssertTrue(store.hasLoadedTranscript)

        tracker.noteLeft()
        // Returning and leaving again must not start a new open or increment leftBeforeLoad.
        tracker.noteVisible(loaded: store.hasLoadedTranscript)
        clock.advance(ms: 200)
        tracker.noteLeft()

        let report = recorder.report()
        XCTAssertEqual(report.chatOpenCached?.count, 1)
        XCTAssertNil(report.chatOpenServer)
        XCTAssertEqual(report.leftBeforeLoad, 0)
    }

    func testOnlyTheOwnerLeavingCountsAsLeft() {
        let (recorder, clock) = makeRecorder()
        var tracker = ChatOpenWaitTracker(recorder: recorder)
        // The app closes a chat it cannot show yet, and opens it again once it loaded.
        tracker.noteVisible(loaded: false)
        clock.advance(ms: 80)
        tracker.update(loaded: false, cached: false, unsupported: true)
        tracker.noteLeft()
        tracker.noteVisible(loaded: true)
        tracker.noteLeft()
        XCTAssertTrue(recorder.report().isEmpty)
        // The owner leaves while it loads.
        tracker.noteVisible(loaded: false)
        tracker.noteLeft()
        XCTAssertEqual(recorder.report().leftBeforeLoad, 1)
    }
}
