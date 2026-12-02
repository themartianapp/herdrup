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
            && ProcessInfo.processInfo.environment["HERDR_DESKTOPREF_CAPTURE"] != "1"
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
}

/// Direct UIKit haptic feedback helpers.
///
/// Prefer this over SwiftUI's `.sensoryFeedback(...)` modifier: on iOS 27 Simulator,
/// `LocationBasedFeedbackAdaptor.generate()` can crash with a dangling `AG::AttributeID`
/// when a view hosting `.sensoryFeedback` unmounts or transitions out in the same update
/// pass as its trigger. Direct UIKit generators have no AttributeGraph dependency.
enum AppHaptics {
    enum ImpactWeight {
        case light, medium, soft
    }

    enum NotificationKind {
        case success, error, warning
    }

    @MainActor static func selection() {
        guard AppMotion.allowed else { return }
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
    }

    @MainActor static func impact(_ weight: ImpactWeight = .light) {
        guard AppMotion.allowed else { return }
        #if os(iOS)
        let style: UIImpactFeedbackGenerator.FeedbackStyle = switch weight {
        case .light: .light
        case .medium: .medium
        case .soft: .soft
        }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
        #endif
    }

    @MainActor static func notification(_ kind: NotificationKind) {
        guard AppMotion.allowed else { return }
        #if os(iOS)
        let type: UINotificationFeedbackGenerator.FeedbackType = switch kind {
        case .success: .success
        case .error: .error
        case .warning: .warning
        }
        UINotificationFeedbackGenerator().notificationOccurred(type)
        #endif
    }
}
