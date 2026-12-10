import Foundation
import XCTest
@testable import HerdrKit

final class AgentPromptHistoryTests: XCTestCase {

    private func decodeTurns(_ entriesJSON: String) throws -> [TranscriptTurn] {
        let entries = try JSONDecoder().decode([TranscriptEntry].self, from: Data(entriesJSON.utf8))
        return TranscriptGrouping.turns(entries)
    }

    // MARK: - Per-agent prompt history extraction

    func testExtractsNewestFirstWithExcerptsTimestampsReplyPreviewsAndOriginFiltering() throws {
        let turns = try decodeTurns(#"""
        [
          {"id":"s0","ts_ms":100,"kind":"summary","text":"Compacted earlier context"},
          {"id":"u1","ts_ms":1000,"kind":"user","text":"First prompt\nwith   extra\nwhitespace","author":"owner"},
          {"id":"r1a","ts_ms":1100,"kind":"reply","text":"Working on it","final":false},
          {"id":"r1b","ts_ms":1200,"kind":"reply","text":"Done with first\ntask","final":true},
          {"id":"u2","ts_ms":2000,"kind":"user","text":"Automated gitmoot nudge","author":"owner","origin":"other"},
          {"id":"u3","ts_ms":3000,"kind":"user","text":"Guest question","author":"guest","author_name":"Sam"},
          {"id":"u4","ts_ms":0,"kind":"user","text":"Zero timestamp ignored","author":"owner"},
          {"id":"u5","ts_ms":4000,"kind":"user","text":"   \n\t  ","author":"owner"},
          {"id":"u6","ts_ms":5000,"kind":"user","text":"Latest prompt","author":"owner"}
        ]
        """#)

        // With honoursOrigin: true, skips summary (promptless), origin == .other, ts == 0, whitespace-only.
        let filtered = AgentPromptHistoryItem.extract(from: turns, honoursOrigin: true)
        XCTAssertEqual(filtered.map(\.turnID), ["u6", "u3", "u1"])
        XCTAssertEqual(filtered[0].excerpt, "Latest prompt")
        XCTAssertEqual(filtered[0].startMs, 5_000)
        XCTAssertNil(filtered[0].replyPreview)

        XCTAssertEqual(filtered[1].excerpt, "Guest question")
        XCTAssertEqual(filtered[1].author, .guest(name: "Sam"))

        XCTAssertEqual(filtered[2].excerpt, "First prompt with extra whitespace")
        XCTAssertEqual(filtered[2].replyPreview, "Done with first task")

        // With honoursOrigin: false, includes u2 (older host without turn origins).
        let unfiltered = AgentPromptHistoryItem.extract(from: turns, honoursOrigin: false)
        XCTAssertEqual(unfiltered.map(\.turnID), ["u6", "u3", "u2", "u1"])
    }

    func testLongExcerptsAndReplyPreviewsTruncateCleanly() throws {
        let longPrompt = String(repeating: "a", count: 300)
        let longReply = String(repeating: "b", count: 250)
        let turns = try decodeTurns(#"""
        [
          {"id":"u1","ts_ms":1000,"kind":"user","text":"\#(longPrompt)","author":"owner"},
          {"id":"r1","ts_ms":1100,"kind":"reply","text":"\#(longReply)","final":true}
        ]
        """#)

        let items = AgentPromptHistoryItem.extract(from: turns)
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].excerpt.count, AgentPromptHistoryItem.maxExcerptLength)
        XCTAssertTrue(items[0].excerpt.hasSuffix("…"))
        XCTAssertEqual(items[0].replyPreview?.count, AgentPromptHistoryItem.maxReplyPreviewLength)
        XCTAssertEqual(items[0].replyPreview?.hasSuffix("…"), true)
    }

    func testAttachmentOnlyPromptProducesReadableExcerpt() throws {
        let singlePhoto = GramAttachmentPrompt.text("", delivered: [
            .init(name: "pic.jpg", isImage: true, messageID: "gram-1")
        ])
        let multiFiles = GramAttachmentPrompt.text("", delivered: [
            .init(name: "a.pdf", isImage: false, messageID: "gram-2"),
            .init(name: "b.png", isImage: true, messageID: "gram-3")
        ])
        let withCaption = GramAttachmentPrompt.text("Review these screenshots", delivered: [
            .init(name: "c.png", isImage: true, messageID: "gram-4")
        ])
        let encodedSingle = String(decoding: try JSONEncoder().encode(singlePhoto), as: UTF8.self)
        let encodedMulti = String(decoding: try JSONEncoder().encode(multiFiles), as: UTF8.self)
        let encodedCaption = String(decoding: try JSONEncoder().encode(withCaption), as: UTF8.self)
        let turns = try decodeTurns(#"""
        [
          {"id":"u1","ts_ms":1000,"kind":"user","text":\#(encodedSingle),"author":"owner"},
          {"id":"u2","ts_ms":2000,"kind":"user","text":\#(encodedMulti),"author":"owner"},
          {"id":"u3","ts_ms":3000,"kind":"user","text":\#(encodedCaption),"author":"owner"}
        ]
        """#)
        let items = AgentPromptHistoryItem.extract(from: turns)
        XCTAssertEqual(items.map(\.turnID), ["u3", "u2", "u1"])
        XCTAssertEqual(items[0].excerpt, "Review these screenshots")
        XCTAssertEqual(items[1].excerpt, "2 attachments")
        XCTAssertEqual(items[2].excerpt, "Photo.jpg")
    }

    func testShortAgeFormattingCoversSecondsMinutesHoursDaysAndBoundaries() {
        let now: UInt64 = 1_700_000_000_000
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: 0, nowMs: now), "")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now + 5_000, nowMs: now), "now")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 59_000, nowMs: now), "now")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 60_000, nowMs: now), "1m")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 3_599_000, nowMs: now), "59m")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 3_600_000, nowMs: now), "1h")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 86_399_000, nowMs: now), "23h")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 86_400_000, nowMs: now), "1d")
        XCTAssertEqual(AgentPromptHistoryItem.shortAge(fromUnixMs: now - 5 * 86_400_000, nowMs: now), "5d")
    }

    // MARK: - Jump plan & one-step window widening

    func testJumpPlanWidensWindowInOneStepForOldPromptsAndSkipsAnimation() throws {
        // 300 rows loaded, only newest 40 drawn (drawnStart = 260). Jumping straight to row 15
        // must widen directly to 15 - topContextPadding in ONE step and snap without animation.
        let plan = try XCTUnwrap(ChatPromptJumpPlan.plan(
            targetRowIndex: 15,
            targetRowID: "prompt:u2",
            currentDrawnStart: 260,
            currentAnchorIndex: 299,
            totalRows: 300,
            reduceMotion: false
        ))
        XCTAssertTrue(plan.needsWindowWidening)
        XCTAssertEqual(plan.windowStartIndex, 15 - ChatPromptJumpPlan.topContextPadding)
        XCTAssertFalse(plan.shouldAnimate, "widened far jump must not drag an animation across hundreds of rows")
        XCTAssertEqual(plan.settleInitialDelayMs, ChatPromptJumpPlan.instantSettleDelayMs)

        // Target near row 0 clamps windowStartIndex cleanly to 0.
        let nearTop = try XCTUnwrap(ChatPromptJumpPlan.plan(
            targetRowIndex: 1,
            targetRowID: "prompt:u0",
            currentDrawnStart: 260,
            currentAnchorIndex: 299,
            totalRows: 300,
            reduceMotion: false
        ))
        XCTAssertTrue(nearTop.needsWindowWidening)
        XCTAssertEqual(nearTop.windowStartIndex, 0)
        XCTAssertFalse(nearTop.shouldAnimate)
    }

    func testJumpPlanAnimatesOnlyShortInWindowHopsAndRespectsReduceMotion() throws {
        // In-window far hop (distance 30 > threshold 12): no widening, no animation.
        let farInWindow = try XCTUnwrap(ChatPromptJumpPlan.plan(
            targetRowIndex: 265,
            targetRowID: "prompt:u20",
            currentDrawnStart: 260,
            currentAnchorIndex: 295,
            totalRows: 300,
            reduceMotion: false
        ))
        XCTAssertFalse(farInWindow.needsWindowWidening)
        XCTAssertEqual(farInWindow.windowStartIndex, 260)
        XCTAssertFalse(farInWindow.shouldAnimate)
        XCTAssertEqual(farInWindow.settleInitialDelayMs, ChatPromptJumpPlan.instantSettleDelayMs)

        // Short in-window hop (distance 5 <= threshold 12): animates when reduceMotion == false.
        let shortHop = try XCTUnwrap(ChatPromptJumpPlan.plan(
            targetRowIndex: 290,
            targetRowID: "prompt:u28",
            currentDrawnStart: 260,
            currentAnchorIndex: 295,
            totalRows: 300,
            reduceMotion: false
        ))
        XCTAssertFalse(shortHop.needsWindowWidening)
        XCTAssertTrue(shortHop.shouldAnimate)
        XCTAssertEqual(shortHop.settleInitialDelayMs, ChatPromptJumpPlan.animatedSettleDelayMs)

        // Same short hop with reduceMotion == true: instant jump.
        let reduced = try XCTUnwrap(ChatPromptJumpPlan.plan(
            targetRowIndex: 290,
            targetRowID: "prompt:u28",
            currentDrawnStart: 260,
            currentAnchorIndex: 295,
            totalRows: 300,
            reduceMotion: true
        ))
        XCTAssertFalse(reduced.shouldAnimate)
        XCTAssertEqual(reduced.settleInitialDelayMs, ChatPromptJumpPlan.instantSettleDelayMs)

        // Out-of-bounds targets return nil.
        XCTAssertNil(ChatPromptJumpPlan.plan(targetRowIndex: -1, targetRowID: "x", currentDrawnStart: 0,
                                             currentAnchorIndex: 0, totalRows: 10, reduceMotion: false))
        XCTAssertNil(ChatPromptJumpPlan.plan(targetRowIndex: 10, targetRowID: "x", currentDrawnStart: 0,
                                             currentAnchorIndex: 0, totalRows: 10, reduceMotion: false))
        XCTAssertNil(ChatPromptJumpPlan.plan(targetRowIndex: 0, targetRowID: "x", currentDrawnStart: 0,
                                             currentAnchorIndex: nil, totalRows: 0, reduceMotion: false))
    }

    // MARK: - Prev / next stepping bounds

    func testPrevAndNextPromptSteppingRespectsBoundsAndOriginFiltering() throws {
        let turns = try decodeTurns(#"""
        [
          {"id":"m1","ts_ms":10,"kind":"user","text":"One","author":"owner"},
          {"id":"other1","ts_ms":20,"kind":"user","text":"Gitmoot","author":"owner","origin":"other"},
          {"id":"guest1","ts_ms":30,"kind":"user","text":"Guest","author":"guest","author_name":"Sam"},
          {"id":"m2","ts_ms":40,"kind":"user","text":"Two","author":"owner"},
          {"id":"m3","ts_ms":50,"kind":"user","text":"Three","author":"owner"}
        ]
        """#)

        // Forward stepping skips .other and .guest when honoursOrigin is true, stops at newest.
        XCTAssertEqual(TranscriptPreviousMine.next(in: turns, after: "m1", honoursOrigin: true), "m2")
        XCTAssertEqual(TranscriptPreviousMine.next(in: turns, after: "m2", honoursOrigin: true), "m3")
        XCTAssertNil(TranscriptPreviousMine.next(in: turns, after: "m3", honoursOrigin: true),
                     "must return nil at newest prompt")
        XCTAssertNil(TranscriptPreviousMine.next(in: turns, after: nil, honoursOrigin: true))
        XCTAssertNil(TranscriptPreviousMine.next(in: turns, after: "missing", honoursOrigin: true))

        // Without turn origins, includes other1 (still skips guest1).
        XCTAssertEqual(TranscriptPreviousMine.next(in: turns, after: "m1", honoursOrigin: false), "other1")
        XCTAssertEqual(TranscriptPreviousMine.next(in: turns, after: "other1", honoursOrigin: false), "m2")

        // nextStart honors in-flight or settled jump that holds, else falls back to boundary.
        let holding = TranscriptPreviousMine.LastJump(turnID: "m1", offset: 400)
        XCTAssertEqual(TranscriptPreviousMine.nextStart(in: turns, boundary: "m2", lastJump: holding, offset: 402), "m1")
        XCTAssertEqual(TranscriptPreviousMine.nextStart(in: turns, boundary: "m2", lastJump: holding, offset: 600), "m2")
        let inFlight = TranscriptPreviousMine.LastJump(turnID: "m2")
        XCTAssertEqual(TranscriptPreviousMine.nextStart(in: turns, boundary: "m1", lastJump: inFlight, offset: 100), "m2")
    }

    // MARK: - Tail-follow & top-sentinel suppression during active jump

    func testJumpCoordinatorSuppressesTailFollowAndTopSentinelDuringActiveJump() {
        var coord = ChatPromptJumpCoordinator()
        XCTAssertFalse(coord.isJumping)
        XCTAssertFalse(coord.suppressesTailFollow)
        XCTAssertFalse(coord.suppressesTopSentinelPaging)
        XCTAssertTrue(coord.allowsAutoTailFollow(loaded: true, followingLatest: true, finding: false,
                                                 userInteracting: false, hasPendingJump: false))
        XCTAssertTrue(coord.allowsDecelerationTailReengage(isAtBottom: true, finding: false, hasPendingJump: false))
        XCTAssertTrue(coord.allowsWindowSlideToTail(landed: true, followingLatest: true, finding: false,
                                                    sendIsLanding: false, hasPendingJump: false))

        // Pending jump before beginJump already suppresses tail-follow snapback.
        XCTAssertFalse(coord.allowsAutoTailFollow(loaded: true, followingLatest: true, finding: false,
                                                  userInteracting: false, hasPendingJump: true))
        XCTAssertFalse(coord.allowsDecelerationTailReengage(isAtBottom: true, finding: false, hasPendingJump: true))
        XCTAssertFalse(coord.allowsWindowSlideToTail(landed: true, followingLatest: true, finding: false,
                                                     sendIsLanding: false, hasPendingJump: true))

        // Active jump suppresses tail-follow, deceleration re-engage, window slide, and top-sentinel paging.
        let gen1 = coord.beginJump(to: "m1")
        XCTAssertTrue(coord.isJumping)
        XCTAssertTrue(coord.suppressesTailFollow)
        XCTAssertTrue(coord.suppressesTopSentinelPaging)
        XCTAssertTrue(coord.isCurrent(turnID: "m1", generation: gen1))
        XCTAssertFalse(coord.allowsAutoTailFollow(loaded: true, followingLatest: true, finding: false,
                                                  userInteracting: false, hasPendingJump: false))
        XCTAssertFalse(coord.allowsDecelerationTailReengage(isAtBottom: true, finding: false, hasPendingJump: false))
        XCTAssertFalse(coord.allowsWindowSlideToTail(landed: true, followingLatest: true, finding: false,
                                                     sendIsLanding: false, hasPendingJump: false))

        // Superseding with a second jump invalidates gen1; completing gen1 must NOT end gen2.
        let gen2 = coord.beginJump(to: "m2")
        XCTAssertFalse(coord.isCurrent(turnID: "m1", generation: gen1))
        XCTAssertTrue(coord.isCurrent(turnID: "m2", generation: gen2))
        coord.completeJump(generation: gen1)
        XCTAssertTrue(coord.isJumping, "stale generation completion must not clear active newer jump")
        XCTAssertTrue(coord.suppressesTailFollow)

        // Completing gen2 lifts suppression cleanly.
        coord.completeJump(generation: gen2)
        XCTAssertFalse(coord.isJumping)
        XCTAssertFalse(coord.suppressesTailFollow)
        XCTAssertFalse(coord.suppressesTopSentinelPaging)
        XCTAssertTrue(coord.allowsDecelerationTailReengage(isAtBottom: true, finding: false, hasPendingJump: false))

        // Cancel immediately retires an active jump.
        let gen3 = coord.beginJump(to: "m3")
        coord.cancel()
        XCTAssertFalse(coord.isJumping)
        XCTAssertFalse(coord.isCurrent(turnID: "m3", generation: gen3))
        XCTAssertNil(coord.activeTurnID)
    }

    // MARK: - Seeded property / fuzz test (300 randomized iterations)

    func testSeededPropertyFuzz300JumpPlansAndPromptExtraction() throws {
        var state: UInt64 = 0xA9E7_7409_2026_1210
        func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }

        for _ in 0..<300 {
            let totalRows = Int(next() % 500) + 1
            let drawnStart = Int(next() % UInt64(totalRows))
            let target = Int(next() % UInt64(totalRows))
            let anchor: Int? = (next() % 4 == 0) ? nil : Int(next() % UInt64(totalRows))
            let reduceMotion = (next() % 2 == 0)

            let plan = try XCTUnwrap(ChatPromptJumpPlan.plan(
                targetRowIndex: target,
                targetRowID: "prompt:t\(target)",
                currentDrawnStart: drawnStart,
                currentAnchorIndex: anchor,
                totalRows: totalRows,
                reduceMotion: reduceMotion
            ))

            // Invariant 1: windowStartIndex is always in bounds and includes targetRowIndex in ONE step.
            XCTAssertGreaterThanOrEqual(plan.windowStartIndex, 0)
            XCTAssertLessThan(plan.windowStartIndex, totalRows)
            XCTAssertLessThanOrEqual(plan.windowStartIndex, target)

            // Invariant 2: widening jumps and Reduce Motion jumps never animate.
            if plan.needsWindowWidening || reduceMotion {
                XCTAssertFalse(plan.shouldAnimate)
                XCTAssertEqual(plan.settleInitialDelayMs, ChatPromptJumpPlan.instantSettleDelayMs)
            }
            if !plan.needsWindowWidening {
                XCTAssertEqual(plan.windowStartIndex, drawnStart)
            } else {
                XCTAssertEqual(plan.windowStartIndex, max(0, target - ChatPromptJumpPlan.topContextPadding))
            }
        }
    }
}
