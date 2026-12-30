import SwiftUI

/// Puts the regular-width sidebar panel out or away, in one of two ways:
///
/// - Beside the pane (`overlays == false`, a wide landscape window): the panel slides out of
///   the way and the pane, padded by its owner, takes the room.
/// - Over the pane (`overlays == true`, any portrait window or a narrow one: an unfolded
///   phone, a portrait iPad, Split View), as Messages does: the pane keeps its full width and
///   layout, the panel slides over it, and the pane is dimmed. A tap on the dimmed pane puts
///   the panel away; a leftward drag on the panel off its rows (header, search, section
///   headers, empty space) or on the dim follows the finger to close it, and one from the
///   window's leading edge pulls it out. A sideways drag that starts on a row is the row's
///   swipe.
///
/// The finger's position is this modifier's own gesture state, so a drag redraws only the
/// offset and the dim: the panel's content (the roster) and the pane are not re-evaluated, and
/// a drag costs the same with ten agents or two hundred.
struct SidebarSlide: ViewModifier {
    /// Whether the panel is out.
    let shown: Bool
    /// The panel floats over the pane rather than standing beside it.
    let overlays: Bool
    /// How far the panel moves to leave the window (its width, inset and a margin).
    let travel: CGFloat
    /// Leading safe-area inset so the closed pull strip reaches from the physical leading edge
    /// to `edgeWidth` inside the safe area (e.g. a side status bar on an unfolded phone).
    let leadingSafeArea: CGFloat
    let reduceMotion: Bool
    /// The curve for a change of `shown`; nil while another gesture (the resize drag) drives it.
    let animation: Animation?
    /// Whether a sideways drag starting at this point (`.global`) may close the panel. False
    /// on a row with swipe actions, whose drag is the row's, and while a row's actions are open
    /// or moving: the same leftward drag puts those away first.
    let mayDragClosed: (CGPoint) -> Bool
    let setShown: (Bool) -> Void

    /// iPadOS' rule for a regular-width window: the sidebar floats over the pane whenever the
    /// window is portrait (taller than wide) or narrower than `sidebarOverlayBelow`, and stands
    /// beside it only in a landscape window at least that wide. So every portrait iPad (the
    /// 13-inch's 1032 pt too) and the unfolded phone overlay. A Mac window has no orientation,
    /// so there only its width counts, as in Messages on the Mac.
    static func overlays(in window: CGSize,
                         onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> Bool {
        window.width < DesignTokens.Size.sidebarOverlayBelow || (!onMac && window.height > window.width)
    }

    /// Whether a window where the sidebar would float has room for both when it is pinned:
    /// the narrowest sidebar and as much again for the pane.
    static func canPin(in window: CGSize) -> Bool {
        window.width >= 2 * DesignTokens.Size.sidebarMin + DesignTokens.Space.stackMedium
    }

    /// A drag on or toward the panel. Gesture state, so SwiftUI puts it back to `idle` when a
    /// drag ends or is cancelled: every drag starts undecided.
    enum DragPhase: Equatable {
        case idle
        /// Looked at and left alone: mostly vertical, rightward, or on a row.
        case declined
        /// The finger's sideways travel while it drives the panel.
        case following(CGFloat)
    }

    /// The drag in progress. Reset with the spring, so a released drag that does not cross
    /// half way springs back from the finger.
    @GestureState private var drag = DragPhase.idle
    /// Whether the drag that just ended was the close drag, for `onEnded` (which runs after
    /// the gesture state is gone) and to suppress simultaneous button taps on the sliding panel.
    /// A reference, so setting it invalidates nothing.
    @State private var claim: DragClaim

    @Environment(\.layoutDirection) private var layoutDirection

    init(shown: Bool, overlays: Bool, travel: CGFloat, leadingSafeArea: CGFloat = 0,
         reduceMotion: Bool, animation: Animation?,
         claim: DragClaim = DragClaim(),
         mayDragClosed: @escaping (CGPoint) -> Bool, setShown: @escaping (Bool) -> Void) {
        self.shown = shown
        self.overlays = overlays
        self.travel = max(1, travel)
        self.leadingSafeArea = max(0, leadingSafeArea)
        self.reduceMotion = reduceMotion
        self.animation = animation
        self.mayDragClosed = mayDragClosed
        self.setShown = setShown
        _claim = State(initialValue: claim)
        _drag = GestureState(wrappedValue: .idle, resetTransaction: Transaction(animation: animation))
    }

    /// Global drag translations are in physical screen coordinates (+x rightward); flip in RTL
    /// so pulling from the leading (right) edge opens and dragging toward it closes.
    private var dragSign: CGFloat { layoutDirection == .rightToLeft ? -1 : 1 }

    /// The leading strip that pulls the closed panel out: narrow, so the pane's own leading
    /// controls (Back, Show sidebar) stay clear of it.
    static let edgeWidth = DesignTokens.Space.stackMedium

    func body(content: Content) -> some View {
        let following: CGFloat? = if case .following(let x) = drag { x } else { nil }
        let offset = min(0, max(-travel, (shown ? 0 : -travel) + (following ?? 0)))
        let progress = 1 + offset / travel
        return ZStack(alignment: .topLeading) {
            if overlays {
                // Mounted while the panel is away too, taking no touches then. Taken out of the
                // tree instead, it stays on top and touchable until the closing spring has fully
                // run out, longer than it looks: a press on the pane's own buttons right after
                // picking an agent was lost to it.
                Palette.sidebarScrim
                    .opacity(progress)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { setShown(false) }
                    .allowsHitTesting(shown)
                    .accessibilityHidden(true)
                // The dim's accessibility element covers only the pane beside the panel. Over the
                // whole window it lay across the panel too, and the panel's own controls read as
                // covered (not hittable) while the sidebar was out. It goes at once, not with the
                // spring: kept and hidden, it still read as an element of the pane.
                if shown {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { setShown(false) }
                        .accessibilityElement()
                        .accessibilityLabel("Close sidebar")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { setShown(false) }
                        .accessibilityIdentifier("sidebar-scrim")
                        .padding(.leading, travel)
                        .ignoresSafeArea()
                        .transition(.identity)
                }
            }
            content
                .offset(x: reduceMotion ? 0 : offset)
                .opacity(reduceMotion ? progress : 1)
                .allowsHitTesting(shown)
                .accessibilityHidden(!shown)
            if overlays && !shown {
                Color.clear
                    .frame(width: leadingSafeArea + Self.edgeWidth)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(openDrag)
                    .ignoresSafeArea(.container, edges: [.top, .bottom, .leading])
                    .accessibilityHidden(true)
            }
        }
        .simultaneousGesture(closeDrag, including: overlays && shown ? .all : .subviews)
        .onChange(of: following == nil) { _, ended in
            if ended && claim.claimed {
                claim.finishClaim()
            }
        }
        .animation(animation, value: shown)
        // Folding to compact width removes the panel mid-drag, and no gesture end follows.
        .onDisappear { if claim.claimed { claim.finishClaim() } }
    }

    /// From the leading edge: the panel follows the finger out, and stays out past half way
    /// (or when flicked).
    private var openDrag: some Gesture {
        DragGesture(minimumDistance: DesignTokens.Space.stackMedium, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state = .following(max(0, value.translation.width * dragSign))
            }
            .onEnded { value in
                let dx = value.translation.width * dragSign
                let predicted = value.predictedEndTranslation.width * dragSign
                if max(dx, predicted) > travel / 2 {
                    setShown(true)
                }
            }
    }

    /// On the panel off its rows, or on the dim: a sideways, leading-ward drag takes the panel
    /// with it, and puts it away past half way (or when flicked). Decided once, at the drag's
    /// first `minimumDistance`: a mostly vertical drag stays the list's scroll for good, even if
    /// it later turns sideways, and one starting on a row stays the row's swipe.
    private var closeDrag: some Gesture {
        DragGesture(minimumDistance: DesignTokens.Space.stackLarge, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                let dx = value.translation.width * dragSign
                switch state {
                case .declined:
                    return
                case .idle:
                    let dy = value.translation.height
                    claim.claimed = dx < 0 && abs(dx) > abs(dy) * 1.5 && mayDragClosed(value.startLocation)
                    guard claim.claimed else {
                        state = .declined
                        return
                    }
                case .following:
                    break
                }
                state = .following(min(0, dx))
            }
            .onEnded { value in
                guard claim.claimed else { return }
                claim.finishClaim()
                let dx = value.translation.width * dragSign
                let predicted = value.predictedEndTranslation.width * dragSign
                if min(dx, predicted) < -travel / 2 {
                    setShown(false)
                }
            }
    }
}

/// `SidebarSlide`'s claim on the drag in progress; a plain reference so it is not view state.
final class DragClaim {
    var claimed = false
    /// Monotonic uptime deadline until which a simultaneous tap on a sidebar control (such as
    /// a tab button that slid under the finger with the panel) is ignored after a close drag.
    private var suppressTapUntil: TimeInterval = 0

    var suppressesTap: Bool {
        claimed || ProcessInfo.processInfo.systemUptime < suppressTapUntil
    }

    func finishClaim() {
        claimed = false
        suppressTapUntil = ProcessInfo.processInfo.systemUptime + 0.15
    }
}
