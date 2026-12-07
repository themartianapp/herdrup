//
//  DisplayThrottle.swift
//  SwiftTerm
//
//  herdr: Shared 60 Hz display scheduling boundary used by `AppleTerminalView`
//  across both `queuePendingDisplay()` and `displayImmediately()`.
//

import Foundation

/// Shared 60 Hz display-scheduling state machine.
///
/// Enforces a single frame-rate boundary across immediate interactive redraws,
/// delayed `asyncAfter` redraws, and direct `updateDisplay` commits:
/// - First interactive output after `>= minIntervalNs` draws immediately.
/// - An already-queued `asyncAfter` callback that wakes `< minIntervalNs` after
///   an immediate or direct redraw is ignored (if superseded) or rescheduled for
///   the exact remaining interval rather than drawing a second time inside the
///   same 16.67 ms frame window.
struct DisplayThrottle {
    static let defaultMinIntervalNs: UInt64 = 16_670_000

    let minIntervalNs: UInt64
    private(set) var lastDrawUptimeNs: UInt64 = 0
    private(set) var scheduledGeneration: UInt64?

    private var nextGeneration: UInt64 = 0

    var isScheduled: Bool { scheduledGeneration != nil }

    init(minIntervalNs: UInt64 = DisplayThrottle.defaultMinIntervalNs) {
        self.minIntervalNs = minIntervalNs
    }

    enum ImmediateDecision: Equatable {
        /// Safe to draw right now (`>= minIntervalNs` elapsed since last dirty commit).
        case drawNow
        /// A draw committed too recently; schedule a delayed callback after `delayNs`.
        case scheduleAfter(delayNs: UInt64, generation: UInt64)
        /// A delayed callback is already scheduled; coalesced.
        case alreadyScheduled
    }

    enum ScheduledDecision: Equatable {
        /// Stale callback (superseded by an immediate draw or newer timer); ignore.
        case ignore
        /// Safe to draw now (`>= minIntervalNs` elapsed since last dirty commit).
        case drawNow
        /// Another draw committed while this callback was in flight; reschedule for `delayNs`.
        case rescheduleAfter(delayNs: UInt64, generation: UInt64)
    }

    /// Remaining nanoseconds until the next draw is allowed, or 0 if allowed now.
    func remainingDelayNs(at now: UInt64) -> UInt64 {
        guard lastDrawUptimeNs != 0 else { return 0 }
        let elapsed = now >= lastDrawUptimeNs ? (now - lastDrawUptimeNs) : 0
        return elapsed >= minIntervalNs ? 0 : (minIntervalNs - elapsed)
    }

    /// Records that a dirty display commit occurred at `now`.
    mutating func noteDisplayCommitted(at now: UInt64) {
        lastDrawUptimeNs = now
    }

    /// Called by `queuePendingDisplay()` (throttled path).
    /// Returns `(delayNs, generation)` if a new timer should be posted, or `nil` if already scheduled.
    mutating func requestThrottledDraw(at now: UInt64) -> (delayNs: UInt64, generation: UInt64)? {
        guard scheduledGeneration == nil else { return nil }
        let remaining = remainingDelayNs(at: now)
        let delay = remaining > 0 ? remaining : minIntervalNs
        return arm(delayNs: delay)
    }

    /// Called by `displayImmediately()` on the main thread (interactive echo path).
    mutating func requestImmediateDraw(at now: UInt64) -> ImmediateDecision {
        let remaining = remainingDelayNs(at: now)
        if remaining == 0 {
            // Supersede any queued throttled callback so it cannot fire right after this draw.
            scheduledGeneration = nil
            return .drawNow
        }
        if scheduledGeneration != nil {
            return .alreadyScheduled
        }
        let armed = arm(delayNs: remaining)
        return .scheduleAfter(delayNs: armed.delayNs, generation: armed.generation)
    }

    /// Called when a scheduled `asyncAfter` callback fires on the main thread.
    mutating func scheduledCallbackFired(generation: UInt64, at now: UInt64) -> ScheduledDecision {
        guard scheduledGeneration == generation else {
            return .ignore
        }
        let remaining = remainingDelayNs(at: now)
        if remaining == 0 {
            scheduledGeneration = nil
            return .drawNow
        }
        let armed = arm(delayNs: remaining)
        return .rescheduleAfter(delayNs: armed.delayNs, generation: armed.generation)
    }

    private mutating func arm(delayNs: UInt64) -> (delayNs: UInt64, generation: UInt64) {
        nextGeneration &+= 1
        let gen = nextGeneration
        scheduledGeneration = gen
        return (delayNs, gen)
    }
}

/// Coalesces background-thread display requests onto a single main-queue hop while
/// preserving interactive (immediate) priority if any coalesced chunk was interactive.
struct BackgroundDisplayCoalescer {
    enum Priority: Equatable {
        case throttled
        case immediate
    }

    private(set) var pendingPriority: Priority?

    /// Records a background-thread display request.
    /// Returns `true` when the caller must enqueue a `DispatchQueue.main.async` hop,
    /// or `false` when a hop is already pending (upgrading its priority to `.immediate`
    /// if an interactive chunk arrived before the main thread drained the hop).
    mutating func enqueue(immediate: Bool) -> Bool {
        let requested: Priority = immediate ? .immediate : .throttled
        if let existing = pendingPriority {
            if requested == .immediate && existing != .immediate {
                pendingPriority = .immediate
            }
            return false
        }
        pendingPriority = requested
        return true
    }

    /// Consumes and clears the pending priority on the main thread before routing to `DisplayThrottle`.
    mutating func take() -> Priority? {
        defer { pendingPriority = nil }
        return pendingPriority
    }
}
