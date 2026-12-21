import SwiftUI

/// Puts the regular-width sidebar panel out or away, in one of two ways:
///
/// - Beside the pane (`overlays == false`, a wide window): the panel slides out of the way and
///   the pane, padded by its owner, takes the room.
/// - Over the pane (`overlays == true`, an unfolded phone or a portrait iPad), as Messages does:
///   the pane keeps its full width and layout, the panel slides over it, and the pane is dimmed.
///   A tap on the dimmed pane puts the panel away; a sideways drag on the panel follows the
///   finger to close it, and one from the window's leading edge pulls it out.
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
    let reduceMotion: Bool
    /// The curve for a change of `shown`; nil while another gesture (the resize drag) drives it.
    let animation: Animation?
    /// Whether a sideways drag on the panel may start closing it. False while a row's swipe
    /// actions are open or moving: the same leftward drag puts those away first.
    let mayDragClosed: () -> Bool
    let setShown: (Bool) -> Void

    /// The finger's sideways travel while it drives the panel; nil at rest. Reset with the
    /// spring, so a released drag that does not cross half way springs back from the finger.
    @GestureState private var drag: CGFloat?
    /// Whether the drag in progress was claimed for closing (sideways and leftward when it
    /// started). A reference, so claiming it invalidates nothing.
    @State private var claim = DragClaim()

    init(shown: Bool, overlays: Bool, travel: CGFloat, reduceMotion: Bool, animation: Animation?,
         mayDragClosed: @escaping () -> Bool, setShown: @escaping (Bool) -> Void) {
        self.shown = shown
        self.overlays = overlays
        self.travel = max(1, travel)
        self.reduceMotion = reduceMotion
        self.animation = animation
        self.mayDragClosed = mayDragClosed
        self.setShown = setShown
        _drag = GestureState(wrappedValue: nil, resetTransaction: Transaction(animation: animation))
    }

    /// The leading strip that pulls the closed panel out: narrow, so the pane's own leading
    /// controls (Back, Show sidebar) stay clear of it.
    static let edgeWidth = DesignTokens.Space.stackMedium

    func body(content: Content) -> some View {
        let offset = min(0, max(-travel, (shown ? 0 : -travel) + (drag ?? 0)))
        let progress = 1 + offset / travel
        return ZStack(alignment: .topLeading) {
            if overlays && (shown || drag != nil) {
                Palette.sidebarScrim
                    .opacity(progress)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { setShown(false) }
                    .accessibilityElement()
                    .accessibilityLabel("Close sidebar")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { setShown(false) }
                    .accessibilityIdentifier("sidebar-scrim")
            }
            content
                .offset(x: reduceMotion ? 0 : offset)
                .opacity(reduceMotion ? progress : 1)
                .allowsHitTesting(shown)
                .accessibilityHidden(!shown)
            if overlays && !shown {
                Color.clear
                    .frame(width: Self.edgeWidth)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(openDrag)
                    .accessibilityHidden(true)
            }
        }
        .simultaneousGesture(closeDrag, including: overlays && shown ? .all : .subviews)
        .animation(animation, value: shown)
    }

    /// From the leading edge: the panel follows the finger out, and stays out past half way
    /// (or when flicked).
    private var openDrag: some Gesture {
        DragGesture(minimumDistance: DesignTokens.Space.stackMedium, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                state = max(0, value.translation.width)
            }
            .onEnded { value in
                if max(value.translation.width, value.predictedEndTranslation.width) > travel / 2 {
                    setShown(true)
                }
            }
    }

    /// On the panel or the dim: a sideways, leftward drag takes the panel with it, and puts it
    /// away past half way (or when flicked). A vertical drag stays the list's scroll.
    private var closeDrag: some Gesture {
        DragGesture(minimumDistance: DesignTokens.Space.stackLarge, coordinateSpace: .global)
            .updating($drag) { value, state, _ in
                // Nil state: a new drag, or one not claimed yet (a cancelled drag never ends).
                if state == nil { claim.claimed = false }
                if !claim.claimed {
                    let dx = value.translation.width, dy = value.translation.height
                    guard dx < 0, abs(dx) > abs(dy) * 1.5, mayDragClosed() else { return }
                    claim.claimed = true
                }
                state = min(0, value.translation.width)
            }
            .onEnded { value in
                guard claim.claimed else { return }
                claim.claimed = false
                if min(value.translation.width, value.predictedEndTranslation.width) < -travel / 2 {
                    setShown(false)
                }
            }
    }
}

/// `SidebarSlide`'s claim on the drag in progress; a plain reference so it is not view state.
final class DragClaim {
    var claimed = false
}
