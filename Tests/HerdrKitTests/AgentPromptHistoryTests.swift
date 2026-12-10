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

    // MARK: - P1-1: Tail-follow restoration when jump settles clamped at bottom

    func testJumpCoordinatorRestoresTailFollowOnlyWhenSettledAtBottomWithoutBlockers() {
        var coord = ChatPromptJumpCoordinator()

        // Jumping to latest answered prompt that settles clamped at bottom re-enables tail-follow.
        let latestGen = coord.beginJump(to: "u16")
        XCTAssertTrue(coord.suppressesTailFollow)
        let restored = coord.completeJump(
            generation: latestGen,
            settledAtBottom: true,
            finding: false,
            userInteracting: false,
            hasPendingJump: false
        )
        XCTAssertTrue(restored, "settling at bottom must restore live tail-follow")
        XCTAssertFalse(coord.isJumping)
        XCTAssertTrue(coord.allowsAutoTailFollow(
            loaded: true,
            followingLatest: restored,
            finding: false,
            userInteracting: false,
            hasPendingJump: false
        ))

        // Jumping to an older prompt (not at bottom) keeps tail-follow OFF.
        let olderGen = coord.beginJump(to: "u5")
        XCTAssertFalse(coord.completeJump(
            generation: olderGen,
            settledAtBottom: false,
            finding: false,
            userInteracting: false,
            hasPendingJump: false
        ))

        // Blockers (Find open, reader interacting, pending jump) must NOT re-enable tail-follow.
        let g1 = coord.beginJump(to: "u16")
        XCTAssertFalse(coord.completeJump(generation: g1, settledAtBottom: true, finding: true))
        let g2 = coord.beginJump(to: "u16")
        XCTAssertFalse(coord.completeJump(generation: g2, settledAtBottom: true, userInteracting: true))
        let g3 = coord.beginJump(to: "u16")
        XCTAssertFalse(coord.completeJump(generation: g3, settledAtBottom: true, hasPendingJump: true))

        // Superseded jump settling at bottom must NOT complete the newer jump or re-enable tail-follow.
        let oldGen = coord.beginJump(to: "u16")
        let newGen = coord.beginJump(to: "u4")
        XCTAssertFalse(coord.completeJump(generation: oldGen, settledAtBottom: true))
        XCTAssertTrue(coord.isJumping)
        XCTAssertTrue(coord.isCurrent(turnID: "u4", generation: newGen))
    }

    // MARK: - P1-3: Pending `Up` older-page fetch must not override newer navigation

    @MainActor
    func testPendingUpOlderPageFetchMergesTurnsWithoutOverridingLaterHistoryPickOrJumpToLatest() async throws {
        func page(_ ids: [String], before: String?) -> String {
            let entries = ids.enumerated().map { idx, id in
                #"{"id":"\#(id)","ts_ms":\#((idx + 1) * 100),"kind":"user","text":"Prompt \#(id)","author":"owner"}"#
            }.joined(separator: ",")
            let beforeJSON = before.map { #""\#($0)""# } ?? "null"
            return #"{"id":"x","result":{"type":"agent_transcript","session_id":"s","entries":[\#(entries)],"before":\#(beforeJSON),"after":"a","pending_ask":null,"working":null}}"#
        }

        let transport = RecordingTransport { _, params in
            switch params["before"] as? String {
            case nil:
                return page(["u14", "u15", "u16"], before: "p2")
            case "p2":
                return page(["u10", "u11", "u12", "u13"], before: "p3")
            case "p3":
                return page(["u8", "u9"], before: nil)
            default:
                return RecordingTransport.errorReply(code: "cursor_expired", message: "unknown")
            }
        }
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        XCTAssertEqual(store.turns.map(\.id), ["u14", "u15", "u16"])

        var coord = ChatPromptJumpCoordinator()

        // 1. User at u14 taps Up -> needs older page, starts async Up search.
        XCTAssertEqual(
            TranscriptPreviousMine.step(in: store.turns, above: "u14", hasOlder: store.hasOlder, honoursOrigin: true),
            .loadOlder
        )
        let searchGen1 = coord.beginPreviousSearch()
        XCTAssertTrue(coord.isSearchingPrevious)
        XCTAssertTrue(coord.isCurrentSearch(generation: searchGen1))
        XCTAssertTrue(coord.suppressesTopSentinelPaging)

        // 2. While p2 is in flight, user opens history and picks u16.
        let pickGen = coord.beginJump(to: "u16")
        XCTAssertGreaterThan(pickGen, searchGen1)
        XCTAssertFalse(coord.isCurrentSearch(generation: searchGen1),
                       "history pick must invalidate the pending Up older-page search")
        XCTAssertFalse(coord.isSearchingPrevious,
                       "stale Up search must not block a subsequent Up tap from u16")
        XCTAssertTrue(coord.isCurrent(turnID: "u16", generation: pickGen))

        // 3. The in-flight older page p2 completes and merges into turns.
        let merged = try await store.loadOlder(client: client)
        XCTAssertTrue(merged)
        XCTAssertEqual(store.turns.map(\.id), ["u10", "u11", "u12", "u13", "u14", "u15", "u16"])

        // Stale Up search wakes up: generation mismatch means it MUST NOT scroll/override u16.
        XCTAssertFalse(coord.isCurrentSearch(generation: searchGen1))
        coord.endPreviousSearch(generation: searchGen1)
        XCTAssertTrue(coord.isCurrent(turnID: "u16", generation: pickGen))
        XCTAssertTrue(coord.isJumping)
        coord.completeJump(generation: pickGen, settledAtBottom: true)

        // 4. User starts another Up search for p3, then taps Jump to latest / switches pane (`cancel()`).
        let searchGen2 = coord.beginPreviousSearch()
        XCTAssertTrue(coord.isCurrentSearch(generation: searchGen2))
        coord.cancel()
        XCTAssertFalse(coord.isCurrentSearch(generation: searchGen2))
        XCTAssertFalse(coord.isSearchingPrevious)
        let merged2 = try await store.loadOlder(client: client)
        XCTAssertTrue(merged2)
        XCTAssertEqual(store.turns.first?.id, "u8")
        // Still cancelled: stale search must not jump to u9.
        XCTAssertFalse(coord.isCurrentSearch(generation: searchGen2))
        XCTAssertNil(coord.activeTurnID)
    }

    // MARK: - P1-4: Cold Terminal-first open never shows false empty state

    @MainActor
    func testColdOpenSheetStateDistinguishesLoadingCacheFailureAndTrueEmpty() async throws {
        var attempt = 0
        let transport = RecordingTransport { _, _ in
            attempt += 1
            switch attempt {
            case 1:
                return RecordingTransport.errorReply(code: "unavailable", message: "session busy")
            case 2:
                return #"{"id":"x","result":{"type":"agent_transcript","session_id":"s","entries":[],"before":null,"after":"a","pending_ask":null,"working":null}}"#
            default:
                return #"{"id":"x","result":{"type":"agent_transcript","session_id":"s","entries":[{"id":"u1","ts_ms":100,"kind":"user","text":"Hello","author":"owner"}],"before":null,"after":"a2","pending_ask":null,"working":null}}"#
            }
        }
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent")

        // 1. Cold open before Chat ever mounted: MUST show loading, never empty.
        XCTAssertFalse(store.loaded)
        XCTAssertFalse(store.hasSnapshot)
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: 0,
                hasLoadedInitial: store.hasSnapshot,
                isLoadingInitial: false,
                initialFailure: nil,
                unsupported: false,
                hasOlder: store.hasOlder
            ),
            .loading
        )

        // 2. Empty disk-cached page while live fetch hasn't settled: loaded == true, hasSnapshot == false -> MUST still show loading!
        let emptyCachedPage = try JSONDecoder().decode(
            AgentTranscriptPage.self,
            from: Data(#"{"session_id":"s","entries":[],"before":null,"after":"a0","pending_ask":null,"working":null}"#.utf8)
        )
        store.showCached(emptyCachedPage)
        XCTAssertTrue(store.loaded)
        XCTAssertTrue(store.isShowingCached)
        XCTAssertFalse(store.hasSnapshot)
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: 0,
                hasLoadedInitial: store.hasSnapshot,
                isLoadingInitial: false,
                initialFailure: nil,
                unsupported: false,
                hasOlder: store.hasOlder
            ),
            .loading,
            "an empty disk-cached page must never masquerade as a completed empty history"
        )

        // 3. Initial live fetch fails: loaded == true, hasSnapshot == false, initialLoadFailed == true -> MUST show failed (with Retry), NOT empty!
        await store.refresh(client: client)
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.hasSnapshot)
        XCTAssertTrue(store.initialLoadFailed)
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: 0,
                hasLoadedInitial: store.hasSnapshot,
                isLoadingInitial: false,
                initialFailure: "omp's session file can't be read right now.",
                unsupported: false,
                hasOlder: store.hasOlder
            ),
            .failed(message: "omp's session file can't be read right now.")
        )

        // While retry is in flight, state transitions back to .loading.
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: 0,
                hasLoadedInitial: false,
                isLoadingInitial: true,
                initialFailure: "omp's session file can't be read right now.",
                unsupported: false,
                hasOlder: false
            ),
            .loading
        )

        // Transient transcript_unsupported without snapshot shows failed (not false empty).
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: 0,
                hasLoadedInitial: false,
                isLoadingInitial: false,
                initialFailure: nil,
                unsupported: true,
                hasOlder: false
            ),
            .failed(message: AgentPromptHistorySheetState.defaultUnavailableMessage)
        )

        // 4. Retry succeeds with 0 prompts: hasSnapshot == true, failure == nil -> ONLY NOW show .empty!
        await store.refresh(client: client)
        XCTAssertTrue(store.hasSnapshot)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: AgentPromptHistoryItem.extract(from: store.turns).count,
                hasLoadedInitial: store.hasSnapshot,
                isLoadingInitial: false,
                initialFailure: nil,
                unsupported: false,
                hasOlder: store.hasOlder
            ),
            .empty(hasOlder: false)
        )

        // 5. Subsequent refresh brings a prompt -> .prompts.
        await store.refresh(client: client)
        XCTAssertEqual(
            AgentPromptHistorySheetState.resolve(
                promptCount: AgentPromptHistoryItem.extract(from: store.turns).count,
                hasLoadedInitial: store.hasSnapshot,
                isLoadingInitial: false,
                initialFailure: nil,
                unsupported: false,
                hasOlder: store.hasOlder
            ),
            .prompts
        )
    }

    // MARK: - P2: Older-page load failures surface error + Retry inside sheet

    @MainActor
    func testOlderPageLoadFailureSurfacesErrorAndRecoversOnRetry() async throws {
        var olderAttempts = 0
        let transport = RecordingTransport { _, params in
            if params["before"] == nil {
                return #"{"id":"x","result":{"type":"agent_transcript","session_id":"s","entries":[{"id":"u2","ts_ms":200,"kind":"user","text":"Second","author":"owner"}],"before":"p2","after":"a","pending_ask":null,"working":null}}"#
            }
            olderAttempts += 1
            if olderAttempts == 1 {
                return RecordingTransport.errorReply(code: "unavailable", message: "timeout")
            }
            return #"{"id":"x","result":{"type":"agent_transcript","session_id":"s","entries":[{"id":"u1","ts_ms":100,"kind":"user","text":"First","author":"owner"}],"before":null,"after":"a","pending_ask":null,"working":null}}"#
        }
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent")
        await store.refresh(client: client)
        XCTAssertTrue(store.hasOlder)
        XCTAssertEqual(
            AgentPromptHistoryOlderState.resolve(hasOlder: store.hasOlder, loadingOlder: store.loadingOlder, olderFailed: false),
            .ready
        )

        // First older-page load fails -> throws, keeps hasOlder == true, resolves to .failed (not silently .ready!).
        do {
            _ = try await store.loadOlder(client: client)
            XCTFail("expected first loadOlder to throw")
        } catch {
            // expected
        }
        XCTAssertTrue(store.hasOlder)
        XCTAssertFalse(store.loadingOlder)
        XCTAssertEqual(
            AgentPromptHistoryOlderState.resolve(
                hasOlder: store.hasOlder,
                loadingOlder: store.loadingOlder,
                olderFailed: true,
                failureMessage: "   "
            ),
            .failed(message: AgentPromptHistoryOlderState.defaultFailureMessage)
        )
        XCTAssertEqual(
            AgentPromptHistoryOlderState.resolve(
                hasOlder: store.hasOlder,
                loadingOlder: store.loadingOlder,
                olderFailed: true,
                failureMessage: "omp's session file can't be read right now."
            ),
            .failed(message: "omp's session file can't be read right now.")
        )

        // Loading state takes precedence while retry is in flight.
        XCTAssertEqual(
            AgentPromptHistoryOlderState.resolve(hasOlder: true, loadingOlder: true, olderFailed: true),
            .loading
        )

        // Retry succeeds -> merges u1, hasOlder becomes false -> .hidden.
        let added = try await store.loadOlder(client: client)
        XCTAssertTrue(added)
        XCTAssertEqual(AgentPromptHistoryItem.extract(from: store.turns).map(\.turnID), ["u2", "u1"])
        XCTAssertFalse(store.hasOlder)
        XCTAssertEqual(
            AgentPromptHistoryOlderState.resolve(hasOlder: store.hasOlder, loadingOlder: store.loadingOlder, olderFailed: false),
            .hidden
        )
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

        var coord = ChatPromptJumpCoordinator()
        var lastGeneration = coord.generation
        var knownSearchGens: [Int] = []

        for step in 0..<300 {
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

            // Invariant 3: unified monotonic generation & tail-follow / search invariants.
            switch next() % 4 {
            case 0:
                let searchGen = coord.beginPreviousSearch()
                XCTAssertGreaterThan(searchGen, lastGeneration)
                lastGeneration = searchGen
                for stale in knownSearchGens {
                    XCTAssertFalse(coord.isCurrentSearch(generation: stale))
                }
                knownSearchGens.append(searchGen)
                XCTAssertTrue(coord.isCurrentSearch(generation: searchGen))
                XCTAssertTrue(coord.suppressesTopSentinelPaging)
            case 1:
                let jumpGen = coord.beginJump(to: "t\(step)")
                XCTAssertGreaterThan(jumpGen, lastGeneration)
                lastGeneration = jumpGen
                for stale in knownSearchGens {
                    XCTAssertFalse(coord.isCurrentSearch(generation: stale))
                }
                XCTAssertFalse(coord.isSearchingPrevious)
                XCTAssertTrue(coord.suppressesTailFollow)
            case 2:
                let atBottom = (next() % 2 == 0)
                let finding = (next() % 3 == 0)
                let interacting = (next() % 5 == 0)
                let pending = (next() % 7 == 0)
                let curGen = coord.generation
                let restored = coord.completeJump(
                    generation: curGen,
                    settledAtBottom: atBottom,
                    finding: finding,
                    userInteracting: interacting,
                    hasPendingJump: pending
                )
                XCTAssertEqual(restored, atBottom && !finding && !interacting && !pending)
            default:
                coord.cancel()
                XCTAssertGreaterThan(coord.generation, lastGeneration)
                lastGeneration = coord.generation
                XCTAssertFalse(coord.isJumping)
                XCTAssertFalse(coord.isSearchingPrevious)
                for stale in knownSearchGens {
                    XCTAssertFalse(coord.isCurrentSearch(generation: stale))
                }
            }
        }
    }
}
