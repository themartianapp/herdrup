import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Shared motion curves, transitions, and guards for interactive polish.
///
/// Every helper checks `allowed` (`!UITestMotion.off` and not in desktop-reference capture)
/// and `accessibilityReduceMotion` so UI tests stay deterministic and Reduce Motion users
/// get instant changes or subtle opacity fades rather than slides, scales, or bounces.
enum AppMotion {
    static let allowed: Bool = {
        #if DEBUG
        return !DesktopReferenceMock.holdsStill && !UITestMotion.off
            && UITestConfig.environment["HERDR_DESKTOPREF_CAPTURE"] != "1"
        #else
        return true
        #endif
    }()

    /// Snappy spring for segmented pills, badges, counts, and small controls.
    static func snappy(reduceMotion: Bool) -> Animation? {
        guard allowed else { return nil }
        return reduceMotion ? .easeInOut(duration: 0.14) : .spring(response: 0.28, dampingFraction: 0.84)
    }

    /// Smooth spring for floating pills, disclosures, banners, and column folds.
    static func smooth(reduceMotion: Bool) -> Animation? {
        guard allowed else { return nil }
        return reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.32, dampingFraction: 0.86)
    }

    /// `snappy` for a change that moves or turns something; under Reduce Motion it happens at once.
    static func snappyMove(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : snappy(reduceMotion: false)
    }

    /// `smooth` for a change that moves other views, as a disclosure does; under Reduce Motion it
    /// happens at once.
    static func smoothMove(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : smooth(reduceMotion: false)
    }

    /// Critically damped smooth curve for floating sidebar collapse/expand (matches desktop `smooth(0.3)`).
    static func sidebar(reduceMotion: Bool) -> Animation? {
        guard allowed else { return nil }
        return reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3)
    }

    /// The overlay sidebar sliding over the pane (Messages on an unfolded phone): a quick,
    /// barely bouncing spring, about 0.2 s to settle by eye, also finishing a released drag.
    static func sidebarOverlay(reduceMotion: Bool) -> Animation? {
        guard allowed else { return nil }
        return reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.24, dampingFraction: 0.9)
    }

    /// Fast ease for tactile button presses and row selection highlights.
    static func press(reduceMotion: Bool) -> Animation? {
        guard allowed else { return nil }
        return .easeOut(duration: reduceMotion ? 0.10 : 0.12)
    }

    /// Subtle crossfade for skeletons resolving, inline errors, and selection highlights.
    static func fade(reduceMotion: Bool, duration: Double = 0.16) -> Animation? {
        guard allowed else { return nil }
        return .easeOut(duration: reduceMotion ? min(duration, 0.12) : duration)
    }

    /// Floating pill entrance/exit (Jump to latest, Gram "New messages").
    /// Emerges slightly from below at 0.85 scale; opacity-only under Reduce Motion.
    static func floatingPillTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .opacity
            .combined(with: .scale(scale: 0.85, anchor: .bottom))
            .combined(with: .offset(y: 6))
    }

    /// Spring pop for compact badges (tab badge, unread count, avatar status, saved mark).
    static func badgeTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .scale(scale: 0.6).combined(with: .opacity)
    }

    /// Notice / toast slide-in from bottom edge + fade; opacity-only under Reduce Motion.
    static func noticeTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .move(edge: .bottom).combined(with: .opacity)
    }

    /// Popover reveal above the composer (@-mention list); opacity-only under Reduce Motion.
    static func popoverTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .opacity
            .combined(with: .scale(scale: 0.96, anchor: .bottomLeading))
            .combined(with: .offset(y: 6))
    }

    /// Cross-scale transition for swapping icon slots (SavedPrompts <-> Send, clear button).
    static func iconSwapTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .scale(scale: 0.78).combined(with: .opacity)
    }

    /// Inline search bar expand/collapse from top edge; opacity-only under Reduce Motion.
    static func searchBarTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .opacity.combined(with: .move(edge: .top))
    }

    /// Attachment chip insertion/removal transition; opacity-only under Reduce Motion.
    static func chipTransition(reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .scale(scale: 0.88).combined(with: .opacity)
    }

    /// Opacity transition gated on `allowed`.
    static var opacityTransition: AnyTransition {
        allowed ? .opacity : .identity
    }

    /// SF Symbol replacement with `.replace.downUp` (copy checkmark morphs);
    /// falls back to `.opacity` under Reduce Motion or `.identity` when motion is off.
    static func symbolReplaceDownUp(reduceMotion: Bool) -> ContentTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .symbolEffect(.replace.downUp)
    }

    /// Standard SF Symbol replacement (`.replace`);
    /// falls back to `.opacity` under Reduce Motion or `.identity` when motion is off.
    static func symbolReplace(reduceMotion: Bool) -> ContentTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .symbolEffect(.replace)
    }

    /// Rolling numeric text transition; `.identity` under Reduce Motion or when motion is off.
    static func numericText(reduceMotion: Bool) -> ContentTransition {
        guard allowed && !reduceMotion else { return .identity }
        return .numericText()
    }

    /// Directional drill-down / step-up transition for hierarchical browsers (e.g. FolderBrowser);
    /// opacity-only under Reduce Motion and `.identity` when motion is off.
    static func drillTransition(forward: Bool, reduceMotion: Bool) -> AnyTransition {
        guard allowed else { return .identity }
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }
}

/// Subtle breathing caret for active 4-digit OTP boxes. Clock-driven via `TimelineView` so it
/// never traps XCUITest idle waits, and holds steady under Reduce Motion or when motion is off.
struct OTPCaret: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let paused = reduceMotion || !AppMotion.allowed
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: paused)) { timeline in
            let seconds = timeline.date.timeIntervalSinceReferenceDate
            let opacity = paused ? 1.0 : 0.28 + 0.72 * (0.5 + 0.5 * cos(seconds * .pi / 0.55))
            Rectangle()
                .fill(Palette.text)
                .frame(width: 2, height: 24)
                .opacity(opacity)
        }
    }
}

extension View {
    /// Under Reduce Motion this view moves or resizes at once when `value` changes, whatever
    /// animation the change came with. Fades outside this view keep theirs.
    func movesAtOnce<V: Equatable>(value: V, reduceMotion: Bool) -> some View {
        transaction(value: value) { if reduceMotion { $0.animation = nil } }
    }

    /// Applies `.symbolEffect(.bounce, value:)` only when motion is allowed and Reduce Motion is off.
    @ViewBuilder
    func guardedSymbolBounce<V: Equatable>(value: V, reduceMotion: Bool) -> some View {
        if AppMotion.allowed && !reduceMotion {
            self.symbolEffect(.bounce, value: value)
        } else {
            self
        }
    }
}

/// Direct UIKit haptic feedback, avoiding SwiftUI `.sensoryFeedback(..., trigger:)` which can
/// crash `LocationBasedFeedbackAdaptor.generate()` (`SIGSEGV`) on iOS 27 when a triggered view
/// unmounts or transitions during the same update pass.
@MainActor
enum AppHaptics {
    enum ImpactStyle {
        case light, medium, soft
    }

    enum NotificationKind {
        case success, error, warning
    }

    static func selection() {
        #if os(iOS)
        guard AppMotion.allowed else { return }
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    static func impact(_ style: ImpactStyle = .light, intensity: CGFloat = 1.0) {
        #if os(iOS)
        guard AppMotion.allowed else { return }
        let uiStyle: UIImpactFeedbackGenerator.FeedbackStyle = switch style {
        case .light: .light
        case .medium: .medium
        case .soft: .soft
        }
        UIImpactFeedbackGenerator(style: uiStyle).impactOccurred(intensity: intensity)
        #endif
    }

    nonisolated(unsafe) static var proofSuccesses = 0

    static func notification(_ kind: NotificationKind) {
        if case .success = kind { proofSuccesses += 1 }
        #if os(iOS)
        guard AppMotion.allowed else { return }
        let uiType: UINotificationFeedbackGenerator.FeedbackType = switch kind {
        case .success: .success
        case .error: .error
        case .warning: .warning
        }
        UINotificationFeedbackGenerator().notificationOccurred(uiType)
        #endif
    }
}
