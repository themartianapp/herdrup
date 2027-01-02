import HerdrKit
import SwiftUI
import UIKit

/// The conversation column's width as laid out, in Chat and Gram (#523 items 2 and 12, #541).
/// On regular width (iPad, Mac) it is the reader's chosen width (`ConversationColumnWidth`),
/// up to the width the conversation has; on compact width (iPhone) it is `compact`, the
/// surface's own cap.
enum ConversationColumnLayout {
    static func width(stored: Double, available: CGFloat, regular: Bool, compact: CGFloat) -> CGFloat {
        guard regular else { return compact }
        // Before the first measurement the chosen width stands, so the column never lays out
        // at zero for a frame.
        guard available > 0 else { return CGFloat(ConversationColumnWidth.sanitized(stored)) }
        return CGFloat(ConversationColumnWidth.displayed(stored: stored, available: Double(available)))
    }
}

private struct SidebarResizeEdgeKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// Where, in window coordinates, the Agents sidebar's resize strip stops taking touches
    /// (it straddles the panel's edge); 0 with no strip. The conversation's leading resize band
    /// starts past it, so the two handles never share a band (herdrup #1128).
    var sidebarResizeEdge: CGFloat {
        get { self[SidebarResizeEdgeKey.self] }
        set { self[SidebarResizeEdgeKey.self] = newValue }
    }
}

/// Where a column resizer sits: names its handles for VoiceOver and the UI tests
/// (`chat-width-handle-left`, `gram-width-readout`).
enum ConversationSurface: String {
    case chat, gram

    var name: String {
        switch self {
        case .chat: return "Chat"
        case .gram: return "Gram"
        }
    }

    var resizeHint: String {
        switch self {
        case .chat: return "Drag to resize the chat. Double-tap to reset to Wide."
        case .gram: return "Drag to resize Gram. Double-tap to reset to Wide."
        }
    }
}

extension View {
    /// Lays the view out in the conversation column, centred: while `active`, the reader's
    /// chosen width on regular width (`ConversationColumnLayout`) and at most `cap` on compact
    /// width; otherwise at most `cap`. Chat's composer, and Gram's feed, header and composer.
    ///
    /// The width is read here, not by the page: a drag re-lays out what this wraps without
    /// re-running the page's body, and so without re-rendering its rows. `probe` names the
    /// column's frame for the UI tests (mock runs only).
    func conversationColumn(_ active: Bool = true, cap: CGFloat = .infinity, probe: String? = nil) -> some View {
        modifier(ConversationColumnFrame(active: active, cap: cap, probe: probe))
    }

    /// Lays the conversation column's resizer (`ConversationColumnResizer`) over this view on
    /// regular width, with this view's width as the most the column can take, when that is
    /// wide enough to resize (`ConversationColumnWidth.isResizable`). `readoutTop` keeps the
    /// readout clear of chrome floating over the view's top.
    func conversationColumnResizer(_ surface: ConversationSurface, readoutTop: CGFloat = 0) -> some View {
        modifier(ConversationColumnResizing(surface: surface, readoutTop: readoutTop))
    }
}

private struct ConversationColumnFrame: ViewModifier {
    let active: Bool
    let cap: CGFloat
    let probe: String?
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.columnEdgeTouches) private var edgeTouches
    @AppStorage(ConversationColumnWidth.storageKey) private var stored = ConversationColumnWidth.defaultWidth
    /// The whole width the column could take.
    @State private var available: CGFloat = 0

    func body(content: Content) -> some View {
        content
            // Both bounds, so the column is exactly its width whatever it holds.
            .frame(minWidth: 0, maxWidth: active
                   ? ConversationColumnLayout.width(stored: stored, available: available,
                                                    regular: sizeClass == .regular, compact: cap)
                   : cap)
            // At the bottom: Chat and Gram open at their newest rows, so it is on screen.
            .background(alignment: .bottom) { edgeProbe(probe) }
            .background {
                if let edgeTouches, sizeClass == .regular { ColumnEdgeTouchesProbe(touches: edgeTouches) }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { available = $0 }
    }
}

/// A UI-test probe (mock runs only) naming an edge: a 1 pt strip along an edge of what it
/// backs, so its frame gives that edge and the width without an accessibility element over the
/// rows (which would stand between a test's press and a bubble). A view that contains other
/// elements does not do for that: the system can report their frames as part of its own.
@ViewBuilder func edgeProbe(_ identifier: String?) -> some View {
    #if DEBUG
    if let identifier, ScreenshotMock.mode != nil {
        Color.clear
            .frame(height: 1)
            .accessibilityElement()
            .accessibilityIdentifier(identifier)
            .accessibilityLabel(identifier)
            .allowsHitTesting(false)
    }
    #endif
}

private struct ConversationColumnResizing: ViewModifier {
    let surface: ConversationSurface
    let readoutTop: CGFloat
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.sidebarResizeEdge) private var sidebarResizeEdge
    /// The wrapped view's frame in the window: its width is the most the column can take.
    @State private var area: CGRect = .zero
    /// The Mac's handles take the pointer themselves (`ConversationColumnResizer.handle`).
    @State private var touches: ColumnEdgeTouches? = ConversationColumnResizer.onMac ? nil : ColumnEdgeTouches()

    func body(content: Content) -> some View {
        content
            .environment(\.columnEdgeTouches, touches)
            // The width the column can take, for the UI tests (`gram-width-area`).
            .background(alignment: .top) { edgeProbe("\(surface.rawValue)-width-area") }
            .overlay {
                // No handles where the column has no room to narrow (iPhone Duo's inner
                // display held tall beside the sidebar): there a drag could not move it. Nor on
                // the iPad while no scroll view carries the drag (Gram empty or without matches).
                if sizeClass == .regular, touches?.hasScrollView ?? true,
                   ConversationColumnWidth.isResizable(available: Double(area.width)) {
                    ConversationColumnResizer(surface: surface, available: area.width, readoutTop: readoutTop,
                                              leadingClearance: max(0, sidebarResizeEdge - area.minX),
                                              touches: touches)
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { area = $0 }
    }
}

private struct ColumnEdgeTouchesKey: EnvironmentKey {
    static let defaultValue: ColumnEdgeTouches? = nil
}

private extension EnvironmentValues {
    /// Set by the resizer for the conversation it wraps; nil with no resizer, and on the Mac.
    var columnEdgeTouches: ColumnEdgeTouches? {
        get { self[ColumnEdgeTouchesKey.self] }
        set { self[ColumnEdgeTouchesKey.self] = newValue }
    }
}

/// The resize bands' touches on the iPad. The bands lie over the conversation's scroll view,
/// and a finger on a SwiftUI handle there never reaches that scroll view: a scroll begun in a
/// band resized the column (#537). So the handles take no touches and the scroll view itself
/// carries the resize drag: one that starts in a band and moves sideways resizes, any other
/// scrolls. The scroll view's own pan waits only for that choice, and only in a band.
@Observable @MainActor
private final class ColumnEdgeTouches: NSObject, UIGestureRecognizerDelegate {
    struct Drag: Equatable {
        let edge: ConversationColumnWidth.Edge
        /// How far the finger is, sideways, from where it went down.
        let translation: CGFloat
        /// The finger lifted. Kept with the last movement: both can come within one update of
        /// the view, which then still has to follow that movement.
        var isOver: Bool
    }

    /// The resize drag under way, or the last one.
    private(set) var drag: Drag?
    /// Double taps in a band so far.
    private(set) var doubleTaps = 0

    /// Whether a scroll view carries the resize drag. Without one the handles are not shown.
    private(set) var hasScrollView = false

    /// The handles' bands on screen: a touch inside one may resize.
    @ObservationIgnored let bands = NSHashTable<ColumnResizeBand.BandView>.weakObjects()
    /// The columns on screen in a scroll view, newest last. Two while one feed fades into
    /// another: the newest one's scroll view carries the drag, and the older one's leaving
    /// does not take it away.
    @ObservationIgnored private var columns: [Column] = []
    @ObservationIgnored private weak var scrollView: UIScrollView?
    @ObservationIgnored private var recognizers: [UIGestureRecognizer] = []
    /// Where the drag's finger went down (window coordinates; the handle moves with the column).
    @ObservationIgnored private var start: (edge: ConversationColumnWidth.Edge, point: CGPoint)?

    private struct Column {
        let probe: ObjectIdentifier
        weak var scrollView: UIScrollView?
    }

    /// `probe`'s column came on screen in `scrollView`.
    func enter(_ probe: UIView, in scrollView: UIScrollView) {
        columns.removeAll { $0.probe == ObjectIdentifier(probe) }
        columns.append(Column(probe: ObjectIdentifier(probe), scrollView: scrollView))
        followNewestColumn()
    }

    /// `probe`'s column left the screen.
    func leave(_ probe: UIView) {
        columns.removeAll { $0.probe == ObjectIdentifier(probe) }
        followNewestColumn()
    }

    private func followNewestColumn() {
        if let newest = columns.last(where: { $0.scrollView != nil })?.scrollView {
            attach(to: newest)
        } else {
            detach()
        }
        // Columns come and go inside a SwiftUI update, so the handles follow just after it. One
        // feed replacing another in that update then never takes them away.
        Task { @MainActor in
            let attached = self.scrollView != nil
            if self.hasScrollView != attached { self.hasScrollView = attached }
        }
    }

    private func attach(to scrollView: UIScrollView) {
        guard scrollView !== self.scrollView else { return }
        detach()
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.maximumNumberOfTouches = 1
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delaysTouchesEnded = false
        recognizers = [pan, doubleTap]
        for recognizer in recognizers {
            recognizer.delegate = self
            scrollView.addGestureRecognizer(recognizer)
        }
        self.scrollView = scrollView
    }

    private func detach() {
        for recognizer in recognizers { recognizer.view?.removeGestureRecognizer(recognizer) }
        recognizers = []
        scrollView = nil
        drag = nil
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began, .changed, .ended:
            guard let start else { return }
            drag = Drag(edge: start.edge, translation: pan.location(in: nil).x - start.point.x,
                        isOver: pan.state == .ended)
        default:
            drag?.isOver = true
        }
    }

    @objc private func doubleTapped() { doubleTaps += 1 }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let point = touch.location(in: nil)
        let band = bands.allObjects.first { $0.window != nil && $0.convert($0.bounds, to: nil).contains(point) }
        guard let edge = band?.edge else { return false }
        if recognizer is UIPanGestureRecognizer, drag?.isOver != false { start = (edge, point) }
        return true
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer is UIPanGestureRecognizer else { return true }
        guard let start else { return false }
        let point = recognizer.location(in: nil)
        return abs(point.x - start.point.x) > abs(point.y - start.point.y)
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        recognizer is UIPanGestureRecognizer && other is UIPanGestureRecognizer
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        recognizer is UITapGestureRecognizer
    }
}

/// Sits in a conversation column and hands the scroll view it scrolls in, if any, to
/// `ColumnEdgeTouches` for as long as the column is on screen. A composer or header column has
/// none.
private struct ColumnEdgeTouchesProbe: UIViewRepresentable {
    let touches: ColumnEdgeTouches

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.touches = touches
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {}

    final class Probe: UIView {
        var touches: ColumnEdgeTouches?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                touches?.leave(self)
                return
            }
            var ancestor = superview
            while let view = ancestor {
                if let scrollView = view as? UIScrollView {
                    touches?.enter(self, in: scrollView)
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

/// One edge's resize band on the iPad: where a touch may start a resize (`ColumnEdgeTouches`
/// finds it by this view's frame) and where a pointer shows the handle. Takes hover events only,
/// so touches still reach the conversation under it. It shows `ColumnResizePointer`'s beam itself:
/// a hover reaches only the topmost view, so a pointer view beside it would take it away.
private struct ColumnResizeBand: UIViewRepresentable {
    let edge: ConversationColumnWidth.Edge
    let touches: ColumnEdgeTouches
    let onHover: (Bool) -> Void

    func makeUIView(context: Context) -> BandView {
        let view = BandView(edge: edge)
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.addGestureRecognizer(UIHoverGestureRecognizer(target: context.coordinator,
                                                           action: #selector(Coordinator.hovered(_:))))
        view.addInteraction(UIPointerInteraction(delegate: context.coordinator.pointer))
        touches.bands.add(view)
        return view
    }

    func updateUIView(_ view: BandView, context: Context) {
        context.coordinator.onHover = onHover
    }

    func makeCoordinator() -> Coordinator { Coordinator(onHover: onHover) }

    final class BandView: UIView {
        let edge: ConversationColumnWidth.Edge

        init(edge: ConversationColumnWidth.Edge) {
            self.edge = edge
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard event?.type == .hover else { return nil }
            return super.hitTest(point, with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        /// Kept here: the interaction holds its delegate weakly.
        let pointer = ColumnResizePointer.Coordinator()
        var onHover: (Bool) -> Void

        init(onHover: @escaping (Bool) -> Void) { self.onHover = onHover }

        @objc func hovered(_ recognizer: UIHoverGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed: onHover(true)
            default: onHover(false)
            }
        }
    }
}

/// The two edge handles that resize the conversation column on regular width, and the
/// readout shown while one is dragged. Laid over the whole conversation, but only the Mac's
/// handles hit-test: on the iPad a touch in a band goes to the conversation under it, whose
/// scroll view tells a resize from a scroll (`ColumnEdgeTouches`). Chat and Gram share the one
/// stored width, so resizing either resizes both.
///
/// Dragging either edge resizes around the centre (each point of drag is two of width) between
/// `ConversationColumnWidth.minimum(available:)` (560 pt, less on a narrower conversation) and
/// the conversation's whole width, snapping to Readable, Wide and Full. A double tap
/// (double click on the Mac) resets to Wide. On the Mac nothing is drawn at rest; a hover shows
/// the edge's hairline and grip, as it does on an iPad with a pointer. On touch the grip shows
/// faintly at rest so it can be found.
private struct ConversationColumnResizer: View {
    let surface: ConversationSurface
    /// The conversation's whole width.
    let available: CGFloat
    let readoutTop: CGFloat
    /// How far the Agents sidebar's resize strip reaches into this view from its leading edge:
    /// the leading band starts past it.
    let leadingClearance: CGFloat
    /// The bands' touches on the iPad; nil on the Mac.
    let touches: ColumnEdgeTouches?

    @AppStorage(ConversationColumnWidth.storageKey) private var stored = ConversationColumnWidth.defaultWidth
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: ConversationColumnWidth.Edge?
    @State private var dragging: ConversationColumnWidth.Edge?
    @State private var dragStartWidth: Double?
    /// Whether a handle's drag is alive. Gesture state: SwiftUI resets it when the drag ends,
    /// is cancelled or loses its handle, so `endDrag` runs on every ending, not only on a
    /// completed `onEnded`, and no cancelled drag leaves its start width, active grip or
    /// readout behind (herdrup #1127).
    @GestureState private var dragAlive = false
    @State private var readoutShown = false
    @State private var hideReadout: Task<Void, Never>?
    /// A new readout per showing: see the overlay in `body`.
    @State private var readoutShowing = 0

    /// The Mac: a pointer, so a narrower hit band and nothing drawn at rest.
    static let onMac = ProcessInfo.processInfo.isiOSAppOnMac
    private static let hitWidth: CGFloat = onMac ? 20 : 44
    private static let readoutHold: Duration = {
        #if DEBUG
        // UI tests read the readout after XCUITest releases the drag.
        if let seconds = UITestConfig.environment["HERDR_COLUMN_WIDTH_READOUT_HOLD"].flatMap(Double.init) {
            return .milliseconds(Int(seconds * 1000))
        }
        #endif
        return .milliseconds(600)
    }()

    private var availableWidth: Double { Double(available) }
    private var width: Double { ConversationColumnWidth.displayed(stored: stored, available: availableWidth) }

    var body: some View {
        // On the column's edges, but never past the conversation's own: at Full the bands sit
        // just inside, so they never cover the sidebar or the window edge.
        let reach = max(0, min(CGFloat(width), available - Self.hitWidth) / 2)
        // At Full the leading band also stays clear of the sidebar's strip (herdrup #1128).
        let leadingReach = max(0, min(reach, (available - Self.hitWidth) / 2 - leadingClearance))
        ZStack {
            handle(.leading).offset(x: -leadingReach)
            handle(.trailing).offset(x: reach)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: dragAlive) { _, alive in
            if !alive { endDrag() }
        }
        .onChange(of: touches?.drag) { _, drag in
            if let drag { dragged(drag.edge, by: drag.translation) }
            if drag?.isOver != false { endDrag() }
        }
        .onChange(of: touches?.doubleTaps) { _, _ in reset() }
        // Each showing inserts a NEW readout (`id`). Re-showing the one that is fading out
        // revived a view in its removal transition, and iOS 27 left it out for good: in CI
        // 40850683066 a drag began 59 ms into the 0.15 s fade and the readout never came back.
        // With a fresh identity the old one finishes fading while the new one fades in. It
        // stays inserted and removed rather than kept transparent: an always-mounted readout
        // stayed in the accessibility tree at rest despite `accessibilityHidden` (40865545206).
        .overlay(alignment: .top) {
            ZStack {
                if readoutShown { readout.id(readoutShowing).transition(.opacity) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: readoutShown)
        }
    }

    private var readout: some View {
        Text(ConversationColumnWidth.readout(width, available: availableWidth))
            .font(Typography.machine(12))
            .tracking(0.3)
            .foregroundStyle(Palette.text)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(Palette.surfaceRaised, in: Capsule())
            .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
            .padding(.top, 14 + readoutTop)
            .allowsHitTesting(false)
            .accessibilityIdentifier("\(surface.rawValue)-width-readout")
    }

    private func handle(_ edge: ConversationColumnWidth.Edge) -> some View {
        let active = dragging == edge
        // Hover only happens with a pointer (the Mac, or an iPad with a trackpad or mouse).
        let shown = dragging != nil || hovered == edge
        let grip = ZStack {
            Rectangle()
                .fill(Palette.hairline)
                .frame(width: 1)
                .opacity(shown ? 1 : 0)
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(active ? Palette.text : Palette.textDim.opacity(0.6))
                .frame(width: 4, height: 40)
                .opacity(shown ? 1 : (Self.onMac ? 0 : 0.25))
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shown)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: active)
        .frame(width: Self.hitWidth)
        .frame(maxHeight: .infinity)
        return Group {
            if let touches {
                grip
                    .allowsHitTesting(false)
                    .background {
                        ColumnResizeBand(edge: edge, touches: touches) { hover(edge, inside: $0) }
                    }
            } else {
                grip
                    .contentShape(Rectangle())
                    .onHover { hover(edge, inside: $0) }
                    .gesture(drag(edge))
                    // Its own recogniser, beside the drag rather than ahead of it, so the drag
                    // is never held back waiting for the tap to fail.
                    .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
            }
        }
        .accessibilityElement()
        .accessibilityIdentifier("\(surface.rawValue)-width-handle-\(edge == .leading ? "left" : "right")")
        .accessibilityLabel("\(surface.name) width")
        .accessibilityValue(ConversationColumnWidth.accessibilityValue(width, available: availableWidth))
        .accessibilityHint(surface.resizeHint)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: choose(ConversationColumnWidth.incremented(width, available: availableWidth))
            case .decrement: choose(ConversationColumnWidth.decremented(width, available: availableWidth))
            @unknown default: break
            }
        }
        .accessibilityAction { reset() }
    }

    private func hover(_ edge: ConversationColumnWidth.Edge, inside: Bool) {
        if inside { hovered = edge } else if hovered == edge { hovered = nil }
    }

    /// The Mac's drag, which starts with the pointer so the column follows it at once. Global
    /// space, because the handle moves with the column while it is dragged.
    private func drag(_ edge: ConversationColumnWidth.Edge) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($dragAlive) { _, alive, _ in alive = true }
            .onChanged { dragged(edge, by: $0.translation.width) }
            .onEnded { _ in endDrag() }
    }

    private func dragged(_ edge: ConversationColumnWidth.Edge, by translation: CGFloat) {
        let start = dragStartWidth ?? width
        if dragStartWidth == nil { dragStartWidth = start }
        guard abs(translation) >= 1 || dragging != nil else { return }
        if dragging == nil {
            dragging = edge
            showReadout()
        }
        let next = ConversationColumnWidth.dragged(from: start, translation: Double(translation),
                                                   edge: edge, available: availableWidth)
        stored = ConversationColumnWidth.stored(for: next, available: availableWidth)
    }

    /// The drag is over, completed or cancelled: the next one starts from the width shown.
    private func endDrag() {
        dragStartWidth = nil
        guard dragging != nil else { return }
        dragging = nil
        scheduleReadoutHide()
    }

    private func choose(_ next: Double) {
        stored = ConversationColumnWidth.stored(for: next, available: availableWidth)
    }

    private func reset() {
        stored = ConversationColumnWidth.resetWidth
        showReadout()
        scheduleReadoutHide()
    }

    private func showReadout() {
        hideReadout?.cancel()
        hideReadout = nil
        if !readoutShown { readoutShowing += 1 }
        readoutShown = true
    }

    private func scheduleReadoutHide() {
        hideReadout?.cancel()
        hideReadout = Task { @MainActor in
            do { try await Task.sleep(for: Self.readoutHold) } catch { return }
            readoutShown = false
        }
    }
}

/// The iPad's resize pointer over a handle (with a trackpad or mouse): a vertical beam with
/// left and right arrows. Takes hover events only, so touches still reach the handle's SwiftUI
/// gesture. Not on the Mac: a Designed-for-iPad app cannot name AppKit's column-resize cursor
/// (SwiftUI's `pointerStyle` is macOS/visionOS only), and a beam there would read as a text
/// cursor; the hover hairline and grip mark the edge instead.
struct ColumnResizePointer: UIViewRepresentable {
    func makeUIView(context: Context) -> HoverOnlyView {
        let view = HoverOnlyView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.addInteraction(UIPointerInteraction(delegate: context.coordinator))
        return view
    }

    func updateUIView(_ view: HoverOnlyView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class HoverOnlyView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard event?.type == .hover else { return nil }
            return super.hitTest(point, with: event)
        }
    }

    final class Coordinator: NSObject, UIPointerInteractionDelegate {
        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            let style = UIPointerStyle(shape: .verticalBeam(length: 24), constrainedAxes: [])
            style.accessories = [UIPointerAccessory.arrow(.left), UIPointerAccessory.arrow(.right)]
            return style
        }
    }
}
