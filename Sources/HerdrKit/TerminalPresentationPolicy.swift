import Foundation

/// Pure reveal policy for a terminal's retained resize cover (`LiveTerminalView`).
///
/// Extracted into `HerdrKit` so the deadline precedence and DEC 2026 interactions
/// can be unit-tested on Linux as well as iOS/macOS.
public enum TerminalPresentationReveal: Sendable {
    public enum Action: Equatable, Sendable {
        case finish
        case wait
        case scheduleQuietReveal
        case requestSafeRepaint
    }

    /// Decides what the presentation controller should do on an evaluation tick.
    ///
    /// The 1 s hard ceiling (`deadlineReached`) takes precedence over EVERY courtesy
    /// hold — keyboard sweep, geometry settle, alternate-buffer switch, AND DEC 2026
    /// synchronized output (`synchronizedOutputActive`) — so a remote TUI that keeps
    /// DEC 2026 open can never freeze the cover past the ceiling.
    public static func evaluate(
        deadlineReached: Bool,
        keyboardSweepActive: Bool,
        geometrySettled: Bool,
        synchronizedOutputActive: Bool,
        startedOnNormalBuffer: Bool,
        currentBufferAlternate: Bool,
        quietReady: Bool,
        hasMatchingCompleteDraw: Bool,
        pendingSafeRepaint: Bool
    ) -> Action {
        if deadlineReached { return .finish }
        guard !keyboardSweepActive else { return .wait }
        guard geometrySettled else { return .wait }
        guard !synchronizedOutputActive else { return .wait }
        if startedOnNormalBuffer, currentBufferAlternate { return .wait }
        guard quietReady else { return .scheduleQuietReveal }
        if hasMatchingCompleteDraw { return .finish }
        return pendingSafeRepaint ? .wait : .requestSafeRepaint
    }
}

/// Synchronizes UIKit first-responder transitions with SwiftUI's `wantsTerminalKeyFocus`
/// binding (`LiveTerminalView`) so:
/// 1. A scroll-arresting tap suppressed inside `scrollSettleWindow` also blocks SwiftTerm's
///    delayed `singleTap` recognizer (~0.3 s behind doubleTap) from taking first responder.
///    So does losing the responder, so a tap on the reply field right after one on the
///    terminal keeps its focus.
/// 2. A genuine focus transition (`focusTap`, `singleTap`, or hardware key) is shielded from
///    an in-flight `updateUIView` pass (e.g. a `rosterAgents` tick) that still carries stale
///    `wantsTerminalKeyFocus == false` before the SwiftUI state update lands.
public struct TerminalFocusSync: Sendable {
    /// How long SwiftTerm's delayed `singleTap` recognizer (which waits for `doubleTap` to
    /// fail, ~0.3 s) stays blocked from auto-focusing the terminal.
    public static let singleTapSuppressionGrace: TimeInterval = 0.45
    /// How long a freshly requested focus transition is shielded from a stale
    /// `updateUIView(wantsTerminalKeyFocus: false)` pass while SwiftUI flushes state.
    public static let pendingFocusGrace: TimeInterval = 0.50

    private var suppressAutoFocusUntil: TimeInterval = 0
    private var pendingFocusRequestedAt: TimeInterval?

    public init() {}

    public mutating func suppressDelayedSingleTap(at now: TimeInterval, window: TimeInterval = 0) {
        suppressAutoFocusUntil = max(suppressAutoFocusUntil, now + window + Self.singleTapSuppressionGrace)
        pendingFocusRequestedAt = nil
    }

    public mutating func clearScrollSuppression() {
        suppressAutoFocusUntil = 0
    }

    public mutating func noteFocusRequested(at now: TimeInterval) {
        pendingFocusRequestedAt = now
    }

    public mutating func clearPendingFocus() {
        pendingFocusRequestedAt = nil
    }

    public func shouldAllowBecomeFirstResponder(now: TimeInterval, directFocusIntended: Bool) -> Bool {
        if directFocusIntended { return true }
        return now >= suppressAutoFocusUntil
    }

    public mutating func shouldSuppressResign(
        now: TimeInterval,
        deliberateCollapse: Bool,
        isForeground: Bool,
        viewOnly: Bool
    ) -> Bool {
        if deliberateCollapse || !isForeground || viewOnly {
            pendingFocusRequestedAt = nil
            return false
        }
        guard let requestedAt = pendingFocusRequestedAt else { return false }
        if now >= requestedAt && now - requestedAt < Self.pendingFocusGrace {
            return true
        }
        pendingFocusRequestedAt = nil
        return false
    }
}
