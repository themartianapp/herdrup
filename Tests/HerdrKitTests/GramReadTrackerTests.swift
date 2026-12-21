import Foundation
import XCTest
@testable import HerdrKit

final class GramReadTrackerTests: XCTestCase {
    private func message(
        _ id: String,
        direction: GramDirection = .agentToOwner,
        unread: Bool = true,
        createdUnixMs: UInt64 = 1_750_000_000_000
    ) -> GramMessage {
        GramMessage(
            id: id,
            direction: direction,
            from: direction == .agentToOwner ? "vetrina" : "owner",
            text: id,
            createdUnixMs: createdUnixMs,
            readByOwner: !unread
        )
    }

    func testFailedMarkReadWaitsOutCooldownThenRetriesAndSucceeds() {
        var tracker = GramReadTracker(retryCooldown: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let messages = [message("g1", unread: true)]
        let visible: Set<String> = ["g1"]

        XCTAssertEqual(tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0).map(\.id), ["g1"])
        XCTAssertTrue(tracker.begin("g1", now: t0))
        XCTAssertTrue(tracker.isInFlight("g1"))
        XCTAssertEqual(tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0).map(\.id), [],
                       "in-flight id must not be surfaced again")

        tracker.failed("g1", now: t0)
        XCTAssertFalse(tracker.isInFlight("g1"))

        // Inside cooldown: suppressed on rapid polls / geometry ticks.
        XCTAssertFalse(tracker.canAttempt("g1", now: t0))
        XCTAssertFalse(tracker.begin("g1", now: t0 + 2.9))
        XCTAssertEqual(tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0 + 2.9).map(\.id), [])

        // At and past cooldown: eligible again on the next poll / bottom-reached sweep.
        let tRetry = t0 + 3.0
        XCTAssertTrue(tracker.canAttempt("g1", now: tRetry))
        XCTAssertEqual(tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: tRetry).map(\.id), ["g1"])
        XCTAssertTrue(tracker.begin("g1", now: tRetry))

        tracker.succeeded("g1")
        XCTAssertFalse(tracker.isInFlight("g1"))
        XCTAssertTrue(tracker.canAttempt("g1", now: tRetry), "success clears failure cooldown")
    }

    func testAlreadyReadOwnerSentAndInFlightIDsAreNeverDoubleSent() {
        var tracker = GramReadTracker(retryCooldown: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let messages = [
            message("unread-1", direction: .agentToOwner, unread: true),
            message("read-1", direction: .agentToOwner, unread: false),
            message("owner-1", direction: .ownerToAgent, unread: true), // owner_to_agent is never unread
            message("unread-2", direction: .agentToOwner, unread: true),
        ]
        let visible: Set<String> = ["unread-1", "read-1", "owner-1", "unread-2"]

        XCTAssertEqual(
            tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0).map(\.id),
            ["unread-1", "unread-2"]
        )

        XCTAssertTrue(tracker.begin("unread-1", now: t0))
        XCTAssertFalse(tracker.begin("unread-1", now: t0), "in-flight id cannot begin twice")
        XCTAssertFalse(tracker.beginForced("unread-1"), "forced begin also refuses an already in-flight id")
        XCTAssertEqual(
            tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0).map(\.id),
            ["unread-2"]
        )

        // Forced begin ignores failure cooldown (used by manual "Read all"), but still deduplicates in-flight.
        tracker.failed("unread-1", now: t0)
        XCTAssertFalse(tracker.begin("unread-1", now: t0 + 1))
        XCTAssertTrue(tracker.beginForced("unread-1"))
        XCTAssertTrue(tracker.isInFlight("unread-1"))
        XCTAssertFalse(tracker.beginForced("unread-1"))
        tracker.succeeded("unread-1")
        XCTAssertFalse(tracker.isInFlight("unread-1"))
    }

    func testResetBackoffAllowsImmediateRetryWhileKeepingInFlightProtected() {
        var tracker = GramReadTracker(retryCooldown: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let messages = [
            message("g1", unread: true),
            message("g2", unread: true),
        ]
        let visible: Set<String> = ["g1", "g2"]

        XCTAssertTrue(tracker.begin("g1", now: t0))
        tracker.failed("g1", now: t0)
        XCTAssertTrue(tracker.begin("g2", now: t0)) // stays in flight

        XCTAssertEqual(tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0 + 0.5).map(\.id), [])

        tracker.resetBackoff()
        XCTAssertEqual(
            tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0 + 0.5).map(\.id),
            ["g1"],
            "resetBackoff unlocks failed g1 immediately while keeping in-flight g2 protected"
        )
        XCTAssertTrue(tracker.isInFlight("g2"))
        XCTAssertTrue(tracker.begin("g1", now: t0 + 0.5))
    }

    func testDueForMarkReadExcludesOffScreenAndDeduplicatesMessages() {
        let tracker = GramReadTracker(retryCooldown: 3)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let messages = [
            message("offscreen-top", unread: true),
            message("visible-1", unread: true),
            message("visible-read", unread: false),
            message("visible-1", unread: true), // duplicate id defensive check
            message("visible-2", unread: true),
            message("offscreen-bottom", unread: true),
        ]
        let visible: Set<String> = ["visible-1", "visible-read", "visible-2", "stale-deleted-id"]

        XCTAssertEqual(
            tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: t0).map(\.id),
            ["visible-1", "visible-2"]
        )
        XCTAssertEqual(
            tracker.dueForMarkRead(visibleIDs: [], messages: messages, now: t0).map(\.id),
            []
        )
    }

    /// Seeded state-machine fuzz test over 300 randomized steps asserting core invariants:
    /// `dueForMarkRead` never returns read, owner-sent, off-screen, in-flight, cooled-down,
    /// or duplicate IDs, and always includes every eligible visible unread ID.
    func testRandomizedStateMachineInvariants() {
        struct SeededRNG: RandomNumberGenerator {
            var state: UInt64 = 0x5EED_6A11_C0DE_0001
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }

        var rng = SeededRNG()
        let cooldown: TimeInterval = 3
        var tracker = GramReadTracker(retryCooldown: cooldown)
        let ids = (0..<8).map { "m\($0)" }
        var modelUnread: [String: Bool] = Dictionary(uniqueKeysWithValues: ids.map { ($0, true) })
        var modelInFlight: Set<String> = []
        var modelFailedAt: [String: Date] = [:]
        var now = Date(timeIntervalSince1970: 10_000)

        for _ in 0..<300 {
            now = now.addingTimeInterval(Double(rng.next() % 5))
            let op = rng.next() % 6
            let id = ids[Int(rng.next() % UInt64(ids.count))]

            switch op {
            case 0:
                let expected = !modelInFlight.contains(id)
                    && (modelFailedAt[id].map { now.timeIntervalSince($0) >= cooldown } ?? true)
                let actual = tracker.begin(id, now: now)
                XCTAssertEqual(actual, expected)
                if actual { modelInFlight.insert(id) }
            case 1:
                let expected = !modelInFlight.contains(id)
                let actual = tracker.beginForced(id)
                XCTAssertEqual(actual, expected)
                if actual { modelInFlight.insert(id) }
            case 2:
                tracker.succeeded(id)
                modelInFlight.remove(id)
                modelFailedAt.removeValue(forKey: id)
                modelUnread[id] = false
            case 3:
                tracker.failed(id, now: now)
                modelInFlight.remove(id)
                modelFailedAt[id] = now
            case 4:
                tracker.resetBackoff()
                modelFailedAt.removeAll()
            default:
                modelUnread[id]?.toggle()
            }

            let visible = Set(ids.filter { _ in rng.next() % 2 == 0 })
            let messages = ids.map { id in
                message(id, unread: modelUnread[id] ?? false)
            }
            let due = tracker.dueForMarkRead(visibleIDs: visible, messages: messages, now: now).map(\.id)
            let expectedDue = ids.filter { id in
                (modelUnread[id] ?? false)
                    && visible.contains(id)
                    && !modelInFlight.contains(id)
                    && (modelFailedAt[id].map { now.timeIntervalSince($0) >= cooldown } ?? true)
            }
            XCTAssertEqual(due, expectedDue)
            XCTAssertEqual(due.count, Set(due).count, "never duplicates IDs")

            let expectedDelay: TimeInterval? = ids.compactMap { id -> TimeInterval? in
                guard (modelUnread[id] ?? false),
                      visible.contains(id),
                      !modelInFlight.contains(id),
                      let failed = modelFailedAt[id] else { return nil }
                return max(0, cooldown - now.timeIntervalSince(failed))
            }.min()
            XCTAssertEqual(tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: now), expectedDelay)
        }
    }

    func testNextRetryDelayTracksShortestVisibleFailedCooldown() {
        var tracker = GramReadTracker(retryCooldown: 3)
        let t0 = Date(timeIntervalSince1970: 2_000)
        let messages = [
            message("offscreen", unread: true),
            message("vis-1", unread: true),
            message("vis-2", unread: true),
            message("vis-read", unread: false),
            message("owner-msg", direction: .ownerToAgent, unread: true),
        ]
        let visible: Set<String> = ["vis-1", "vis-2", "vis-read", "owner-msg"]

        XCTAssertNil(tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: t0))

        // Off-screen failure does not schedule a retry while invisible.
        XCTAssertTrue(tracker.begin("offscreen", now: t0))
        tracker.failed("offscreen", now: t0)
        XCTAssertNil(tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: t0 + 0.5))

        // Two visible failures at different times: picks the earliest expiring cooldown.
        XCTAssertTrue(tracker.begin("vis-1", now: t0))
        tracker.failed("vis-1", now: t0)
        XCTAssertTrue(tracker.begin("vis-2", now: t0 + 1.0))
        tracker.failed("vis-2", now: t0 + 1.0)

        let delayAt15 = tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: t0 + 1.5)
        XCTAssertNotNil(delayAt15)
        XCTAssertEqual(delayAt15 ?? -1, 1.5, accuracy: 0.001)

        // Once vis-1 is in flight (forced retry), nextRetryDelay tracks vis-2.
        XCTAssertTrue(tracker.beginForced("vis-1"))
        let delayWithVis1InFlight = tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: t0 + 1.5)
        XCTAssertNotNil(delayWithVis1InFlight)
        XCTAssertEqual(delayWithVis1InFlight ?? -1, 2.5, accuracy: 0.001)

        // Past cooldown clamps to 0.
        XCTAssertEqual(tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: t0 + 5.0), 0)

        // resetBackoff clears scheduled delays.
        tracker.resetBackoff()
        XCTAssertNil(tracker.nextRetryDelay(visibleIDs: visible, messages: messages, now: t0 + 1.5))
    }

    func testCanAutoMarkReadBlocksSearchOffscreenSavedAndUnlanded() {
        XCTAssertTrue(GramReadTracker.canAutoMarkRead(
            didInitialScroll: true, isTabActive: true, mountsChat: true, showingSaved: false, isSearching: false
        ))
        XCTAssertFalse(GramReadTracker.canAutoMarkRead(
            didInitialScroll: false, isTabActive: true, mountsChat: true, showingSaved: false, isSearching: false
        ))
        XCTAssertFalse(GramReadTracker.canAutoMarkRead(
            didInitialScroll: true, isTabActive: false, mountsChat: true, showingSaved: false, isSearching: false
        ))
        XCTAssertFalse(GramReadTracker.canAutoMarkRead(
            didInitialScroll: true, isTabActive: true, mountsChat: false, showingSaved: false, isSearching: false
        ))
        XCTAssertFalse(GramReadTracker.canAutoMarkRead(
            didInitialScroll: true, isTabActive: true, mountsChat: true, showingSaved: true, isSearching: false
        ))
        XCTAssertFalse(GramReadTracker.canAutoMarkRead(
            didInitialScroll: true, isTabActive: true, mountsChat: true, showingSaved: false, isSearching: true
        ))
    }

    func testNewerTipAndFollowPolicyHandleBurstsAndSameMillisecondArrivals() {
        XCTAssertTrue(GramReadTracker.isNewerTip(
            oldID: "g1", oldUnixMs: 1_000, newID: "gb1", newUnixMs: 1_001
        ))
        XCTAssertTrue(GramReadTracker.isNewerTip(
            oldID: "gb1", oldUnixMs: 1_001, newID: "gb2", newUnixMs: 1_001
        ), "distinct message arriving in the same millisecond still advances the tip")
        XCTAssertFalse(GramReadTracker.isNewerTip(
            oldID: "gb2", oldUnixMs: 1_001, newID: "gb2", newUnixMs: 1_001
        ), "same message id is not a new arrival")
        XCTAssertFalse(GramReadTracker.isNewerTip(
            oldID: "gb2", oldUnixMs: 1_001, newID: "g1", newUnixMs: 1_000
        ), "older tip after a delete must not trigger bottom-follow")

        // Stays pinned while a prior arrival's bottom-follow settle is in flight even if
        // newly inserted rows momentarily pushed the bottom marker off-screen (`atBottom == false`).
        XCTAssertTrue(GramReadTracker.shouldFollowNewTip(atBottom: true, followingBottom: false, isPendingPost: false))
        XCTAssertTrue(GramReadTracker.shouldFollowNewTip(atBottom: false, followingBottom: true, isPendingPost: false))
        XCTAssertTrue(GramReadTracker.shouldFollowNewTip(atBottom: false, followingBottom: false, isPendingPost: true))
        XCTAssertFalse(GramReadTracker.shouldFollowNewTip(atBottom: false, followingBottom: false, isPendingPost: false))
    }

    func testFeedMountTrackerPreventsStaleUnmountFromClobberingLiveMount() {
        var tracker = FeedMountTracker()

        // Normal mount -> active row/unmount sequence.
        let mount1 = tracker.beginMount()
        XCTAssertNotEqual(mount1, 0)
        XCTAssertTrue(tracker.isCurrent(mount1))
        XCTAssertFalse(tracker.isCurrent(0))

        // Overlapping remount (e.g., compact <-> regular or rapid swap): mount2 appears before
        // mount1's onDisappear fires.
        let mount2 = tracker.beginMount()
        XCTAssertNotEqual(mount2, mount1)
        XCTAssertFalse(tracker.isCurrent(mount1), "stale mount must no longer own shared visibility")
        XCTAssertTrue(tracker.isCurrent(mount2), "new mount owns shared visibility")

        // Stale mount1's onDisappear must NOT reset shared state or invalidate mount2.
        XCTAssertFalse(tracker.endMount(mount1))
        XCTAssertTrue(tracker.isCurrent(mount2))

        // Live mount2's normal unmount resets shared state once and rejects duplicate teardowns.
        XCTAssertTrue(tracker.endMount(mount2))
        XCTAssertFalse(tracker.isCurrent(mount2))
        XCTAssertFalse(tracker.endMount(mount2))
    }
}
