import Testing
@testable import SwiftTerm

@Suite("herdr 60 Hz display throttle")
struct DisplayThrottleTests {
    private let frameNs: UInt64 = DisplayThrottle.defaultMinIntervalNs // 16_670_000 ns

    @Test
    func queuedCallbackAfterImmediateInteractiveRedrawNeverDrawsEarly() {
        var throttle = DisplayThrottle(minIntervalNs: frameNs)
        var drawTimes: [UInt64] = []

        // t = 0 ms: background chunk queues throttled redraw for t = 16.67 ms.
        let queued = throttle.requestThrottledDraw(at: 0)
        #expect(queued != nil)
        let firstTimerGen = queued!.generation
        let firstTimerDue = queued!.delayNs
        #expect(firstTimerDue == frameNs)

        // t = 15 ms: interactive input echo arrives -> immediate draw allowed (first draw).
        let tImmediate: UInt64 = 15_000_000
        #expect(throttle.requestImmediateDraw(at: tImmediate) == .drawNow)
        throttle.noteDisplayCommitted(at: tImmediate)
        drawTimes.append(tImmediate)

        // t = 16 ms: another chunk dirties the terminal -> must schedule for remaining 15.67 ms.
        let tDirty: UInt64 = 16_000_000
        let second = throttle.requestThrottledDraw(at: tDirty)
        #expect(second != nil)
        #expect(second!.delayNs == frameNs - (tDirty - tImmediate))

        // t = 16.67 ms: the ALREADY-QUEUED first callback fires only 1.67 ms after tImmediate.
        // It MUST be ignored rather than causing a second redraw inside the 16.67 ms window.
        #expect(throttle.scheduledCallbackFired(generation: firstTimerGen, at: firstTimerDue) == .ignore)

        // t = 31.67 ms: the second callback fires exactly 16.67 ms after tImmediate -> draws.
        let tSecondDue = tDirty + second!.delayNs
        #expect(throttle.scheduledCallbackFired(generation: second!.generation, at: tSecondDue) == .drawNow)
        throttle.noteDisplayCommitted(at: tSecondDue)
        drawTimes.append(tSecondDue)

        #expect(drawTimes.count == 2)
        #expect(drawTimes[1] - drawTimes[0] >= frameNs)
    }

    @Test
    func directDisplayCommitReschedulesInFlightCallbackForRemainingInterval() {
        var throttle = DisplayThrottle(minIntervalNs: frameNs)

        // t = 0 ms: throttled redraw queued for t = 16.67 ms.
        let first = throttle.requestThrottledDraw(at: 0)!
        let firstDue = first.delayNs

        // t = 15 ms: direct updateDisplay (e.g. scrollTo) commits without clearing timer.
        let tDirect: UInt64 = 15_000_000
        throttle.noteDisplayCommitted(at: tDirect)

        // t = 16 ms: another dirty update coalesces onto the already-scheduled timer.
        #expect(throttle.requestThrottledDraw(at: 16_000_000) == nil)

        // t = 16.67 ms: callback wakes only 1.67 ms after tDirect -> must reschedule for 15.0 ms!
        let decision = throttle.scheduledCallbackFired(generation: first.generation, at: firstDue)
        guard case .rescheduleAfter(let remaining, let nextGen) = decision else {
            Issue.record("expected rescheduleAfter, got \(decision)")
            return
        }
        #expect(remaining == frameNs - (firstDue - tDirect))
        #expect(firstDue + remaining == tDirect + frameNs)

        // Old generation is now stale; firing it early is ignored.
        #expect(throttle.scheduledCallbackFired(generation: first.generation, at: firstDue + 1_000_000) == .ignore)

        // Even if OS timer jitter wakes nextGen 0.5 ms early, it reschedules again instead of drawing early.
        let earlyWake = firstDue + remaining - 500_000
        let earlyDecision = throttle.scheduledCallbackFired(generation: nextGen, at: earlyWake)
        guard case .rescheduleAfter(let tinyRemaining, let finalGen) = earlyDecision else {
            Issue.record("expected rescheduleAfter on early wake, got \(earlyDecision)")
            return
        }
        #expect(tinyRemaining == 500_000)

        // Firing at exact boundary allows the draw.
        let finalDue = earlyWake + tinyRemaining
        #expect(throttle.scheduledCallbackFired(generation: finalGen, at: finalDue) == .drawNow)
        #expect(finalDue - tDirect >= frameNs)
    }

    @Test
    func interleavedImmediateThrottledAndDirectBurstNeverDrawsWithin16msAndFlushesAllDirtyState() {
        var throttle = DisplayThrottle(minIntervalNs: frameNs)
        var timers: [(due: UInt64, gen: UInt64)] = []
        var drawTimes: [UInt64] = []
        var dirty = false
        var lastDirtyAt: UInt64 = 0

        func commitIfDirty(at now: UInt64) {
            guard dirty else { return }
            if let prev = drawTimes.last {
                #expect(now - prev >= frameNs, "two dirty draws occurred only \(now - prev) ns apart")
            }
            dirty = false
            throttle.noteDisplayCommitted(at: now)
            drawTimes.append(now)
        }

        func drainTimers(upTo limit: UInt64) {
            while true {
                timers.sort { $0.due < $1.due }
                guard let next = timers.first, next.due <= limit else { break }
                timers.removeFirst()
                switch throttle.scheduledCallbackFired(generation: next.gen, at: next.due) {
                case .ignore:
                    break
                case .drawNow:
                    commitIfDirty(at: next.due)
                case .rescheduleAfter(let delayNs, let gen):
                    timers.append((due: next.due + delayNs, gen: gen))
                }
            }
        }

        var seed: UInt64 = 0x60F9_2026_1207
        func nextRand() -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return seed
        }

        var now: UInt64 = 0
        for _ in 0..<300 {
            now += (nextRand() % 5_000_000) + 500_000 // +0.5 ms to +5.5 ms
            drainTimers(upTo: now)

            dirty = true
            lastDirtyAt = now
            let kind = nextRand() % 3
            if kind == 0 {
                // Interactive immediate path
                switch throttle.requestImmediateDraw(at: now) {
                case .drawNow:
                    commitIfDirty(at: now)
                case .scheduleAfter(let delayNs, let gen):
                    timers.append((due: now + delayNs, gen: gen))
                case .alreadyScheduled:
                    break
                }
            } else {
                // Throttled path
                if let scheduled = throttle.requestThrottledDraw(at: now) {
                    timers.append((due: now + scheduled.delayNs, gen: scheduled.generation))
                }
            }
        }

        // Drain all remaining timers after the burst settles.
        drainTimers(upTo: now + 10 * frameNs)

        #expect(!dirty, "final dirty frame must never be stranded undrawn")
        #expect(!drawTimes.isEmpty)
        #expect(drawTimes.last! >= lastDirtyAt)
        for i in 1..<drawTimes.count {
            #expect(drawTimes[i] - drawTimes[i - 1] >= frameNs)
        }
    }

    @Test
    func backgroundDisplayCoalescerSharesOneMainQueueHopAndPreservesInteractivePriority() {
        var coalescer = BackgroundDisplayCoalescer()

        // 1) Burst of ordinary background chunks posts exactly ONE main-queue hop.
        #expect(coalescer.enqueue(immediate: false) == true)
        #expect(coalescer.enqueue(immediate: false) == false)
        #expect(coalescer.enqueue(immediate: false) == false)
        #expect(coalescer.take() == .throttled)
        #expect(coalescer.take() == nil)

        // 2) Ordinary chunk followed by interactive chunk reuses the single pending hop
        //    and upgrades its priority to `.immediate`.
        #expect(coalescer.enqueue(immediate: false) == true)
        #expect(coalescer.enqueue(immediate: true) == false)
        #expect(coalescer.enqueue(immediate: false) == false)
        #expect(coalescer.take() == .immediate)
        #expect(coalescer.pendingPriority == nil)

        // 3) Interactive chunk followed by ordinary chunks keeps `.immediate` on one hop.
        #expect(coalescer.enqueue(immediate: true) == true)
        #expect(coalescer.enqueue(immediate: false) == false)
        #expect(coalescer.take() == .immediate)

        // 4) Next background chunk after main thread calls `take()` posts a fresh hop.
        #expect(coalescer.enqueue(immediate: false) == true)
        #expect(coalescer.take() == .throttled)
    }
}
