import SwiftUI
import UIKit
import HerdrKit

// Agent folders and stars in the Agents list (herdrup#552, proposal B): the folder row, its
// picture, and the swipe-left actions on an agent row.

/// A folder as one row: its agents' avatars, the name and agent count, the line that says who
/// needs you, and the amber (waiting) and red (stopped) counts. Drawn to the agent card's
/// metrics so the two sit together in the list and the iPad/Mac sidebar.
struct AgentFolderRow: View, Equatable {
    let summary: AgentFolderSummary
    let sidebar: Bool
    let separator: Bool
    var showBackgroundWork: Bool = false
    /// Whether chevron/count state-change animations run. Suppressed while filtering via
    /// search so typing one character does not fire simultaneous animations across every folder.
    var animateChanges: Bool = true
    /// The app's text-size setting (`Typography.scale`), an input so a change redraws.
    var textScale: CGFloat = Typography.scale
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: AgentFolderRow, rhs: AgentFolderRow) -> Bool {
        MainActor.assumeIsolated {
            lhs.summary == rhs.summary
                && lhs.sidebar == rhs.sidebar
                && lhs.separator == rhs.separator
                && lhs.showBackgroundWork == rhs.showBackgroundWork
                && lhs.animateChanges == rhs.animateChanges
                && lhs.textScale == rhs.textScale
        }
    }

    private var displayedBackgroundWork: AgentBackgroundWork? {
        showBackgroundWork ? summary.backgroundWork : nil
    }

    var body: some View {
        #if DEBUG
        let _ = RosterRenderCounts.recordFolder()
        #endif
        HStack(alignment: .center, spacing: 0) {
            Color.clear.frame(width: DesignTokens.Space.rowLead, height: 1)
            AgentFolderPicture(members: Array(summary.members.prefix(4)),
                               diameter: sidebar ? DesignTokens.Size.avatarSidebar : DesignTokens.Size.avatarPhone)
                .padding(.trailing, DesignTokens.Space.avatarGap)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Text(summary.folder.name)
                        .font(.system(size: (sidebar ? DesignTokens.Text.RowName.size
                                                     : DesignTokens.Text.RowNamePhone.size) * textScale,
                                      weight: sidebar ? DesignTokens.Text.RowName.weight
                                                      : DesignTokens.Text.RowNamePhone.weight))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Text(summary.agentCountText)
                        .font(Typography.app(sidebar ? DesignTokens.Text.RowAge.size : DesignTokens.Text.RowAgePhone.size))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                        .fixedSize()
                    if let work = displayedBackgroundWork, work.total > 0 {
                        BackgroundWorkMark(
                            count: work.total,
                            sidebar: sidebar,
                            spacing: 4,
                            accessibilityLabel: work.accessibilityLabel ?? "\(work.total) running in background",
                            identifier: "agent-folder-background-\(summary.folder.id)"
                        )
                        .transition(animateChanges ? AppMotion.badgeTransition(reduceMotion: reduceMotion) : .identity)
                    }
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    if summary.waitingCount > 0 {
                        CountPill(count: summary.waitingCount, fill: Palette.waiting, animateChanges: animateChanges)
                            .transition(animateChanges ? AppMotion.badgeTransition(reduceMotion: reduceMotion) : .identity)
                    }
                    if summary.stoppedCount > 0 {
                        CountPill(count: summary.stoppedCount, fill: Palette.died, animateChanges: animateChanges)
                            .transition(animateChanges ? AppMotion.badgeTransition(reduceMotion: reduceMotion) : .identity)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textFaint)
                        .rotationEffect(.degrees(summary.isOpen ? 90 : 0))
                        .animation(animateChanges ? AgentFolderMotion.chevron(reduceMotion: reduceMotion) : nil,
                                   value: summary.isOpen)
                        .accessibilityHidden(true)
                }
                .animation(animateChanges ? AppMotion.snappy(reduceMotion: reduceMotion) : nil, value: summary.waitingCount)
                .animation(animateChanges ? AppMotion.snappy(reduceMotion: reduceMotion) : nil, value: summary.stoppedCount)
                .animation(animateChanges ? AppMotion.snappy(reduceMotion: reduceMotion) : nil, value: displayedBackgroundWork?.total ?? 0)
                Text(summary.summaryLine)
                    .font(.system(size: (sidebar ? DesignTokens.Text.RowPreview.size
                                                 : DesignTokens.Text.RowPreviewPhone.size) * textScale))
                    .foregroundStyle(summary.waitingCount > 0 ? Palette.text : Palette.textDim)
                    .lineLimit(1)
            }
            .padding(.trailing, DesignTokens.Space.rowTrail)
            .frame(maxWidth: .infinity)
            .frame(height: (sidebar ? DesignTokens.Size.agentRow : DesignTokens.Size.agentRowPhone) * max(1, textScale),
                   alignment: .center)
            .overlay(alignment: .bottom) {
                if separator {
                    Rectangle().fill(Palette.hairline).frame(height: 1 / displayScale)
                        .padding(.trailing, DesignTokens.Space.rowTrail)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

/// The amber / red count capsule (`text.countPill`, 22 pt, ground ink): a closed folder's
/// waiting and stopped counts, and the badges on Settings' suggestions rows.
struct CountPill: View {
    let count: Int
    let fill: Color
    var animateChanges: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text("\(count)")
            .font(Typography.app(DesignTokens.Text.CountPill.size, DesignTokens.Text.CountPill.weight))
            .monospacedDigit()
            .contentTransition(animateChanges ? AppMotion.numericText(reduceMotion: reduceMotion) : .identity)
            .foregroundStyle(Palette.ground)
            .padding(.horizontal, 7)
            .frame(minWidth: 22, minHeight: 22)
            .background(Capsule().fill(fill))
            .animation(animateChanges ? AppMotion.snappy(reduceMotion: reduceMotion) : nil, value: count)
    }
}

/// The folder picture: up to four of its agents' own avatars (photo, mascot or initial tile,
/// as their rows draw them) in a round tile, two to a line. Each cell is found by its agent:
/// `folder-avatar-<name>`, its value the kind drawn (`mascot:<id>`, `image`, `initial`).
/// Plain stacks: no lazy container inside a row of the lazy roster.
struct AgentFolderPicture: View {
    let members: [AgentRow]
    let diameter: CGFloat

    var body: some View {
        let cell = (diameter - 17) / 2
        let lines = stride(from: 0, to: members.count, by: 2).map { Array(members[$0..<min($0 + 2, members.count)]) }
        VStack(spacing: 3) {
            ForEach(lines.indices, id: \.self) { line in
                HStack(spacing: 3) {
                    ForEach(lines[line]) { row in
                        AgentAvatarView(agent: row.info, name: row.title, size: cell,
                                        accessibilityID: "folder-avatar-\(row.title)")
                    }
                }
            }
        }
        .frame(width: diameter, height: diameter)
        .background(Circle().fill(Palette.surfaceRaised))
        .overlay(Circle().stroke(Palette.hairline, lineWidth: 1))
    }
}

/// One action behind a row, revealed by swiping: a small `tint` circle with its icon in `ink`,
/// named `title` for VoiceOver.
struct RowSwipeAction: Identifiable {
    let title: String
    let systemImage: String
    let tint: Color
    var ink: Color = Palette.ground
    let identifier: String
    let action: () -> Void
    var id: String { identifier }
}

extension View {
    /// Swipe left to reveal `actions` at the row's trailing edge, as in Messages and Mail.
    /// `actions[0]` sits next to the row, the rest outward toward the edge (Messages: Hide
    /// Alerts, then Delete). No actions, no swipe. The swipe itself is `swipes`' one pan on the
    /// list's scroll view; this row observes only its own `RowSwipeController.Box`, so a swipe
    /// redraws that row only.
    func trailingSwipeActions(_ actions: [RowSwipeAction], id: String,
                              in swipes: RowSwipeController) -> some View {
        modifier(RowSwipeActionsModifier(actions: actions, id: id, swipes: swipes))
    }
}

/// Messages' row swipe: the row slides left on a raised rounded fill and its actions come up
/// beside it as small circles (`swipeActionCircle`, each in a 44 pt touch target), the colour
/// only on the circles. No full-height coloured blocks.
private struct RowSwipeActionsModifier: ViewModifier {
    let actions: [RowSwipeAction]
    let id: String
    let swipes: RowSwipeController

    private static let touch = DesignTokens.Size.topBarRow
    private static let spacing = DesignTokens.Space.stackTight
    private static let inset = DesignTokens.Space.stackMedium
    private var revealWidth: CGFloat {
        let count = CGFloat(actions.count)
        return count * Self.touch + (count - 1) * Self.spacing + 2 * Self.inset
    }

    func body(content: Content) -> some View {
        if actions.isEmpty {
            content
        } else {
            let box = swipes.box(id)
            let width = revealWidth
            let offset = max(min(0, (box.revealed ? -width : 0) + box.drag), -(width + 24))
            let revealedNow = offset < 0
            // How far the row has uncovered its actions: the circles grow and fade in with it.
            let progress = min(1, abs(offset) / width)
            // The row lifts onto a rounded raised fill while it is off its place, and the
            // actions sit behind it, centred on its height, showing as it slides.
            content
                .background {
                    if revealedNow {
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous)
                            .fill(Palette.surfaceRaised)
                    }
                }
                .offset(x: offset)
                .background(alignment: .trailing) {
                    if revealedNow || box.revealed {
                        HStack(spacing: Self.spacing) {
                            ForEach(actions) { action in
                                Button {
                                    swipes.close(id)
                                    action.action()
                                } label: {
                                    Image(systemName: action.systemImage)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(action.ink)
                                        .frame(width: DesignTokens.Size.swipeActionCircle,
                                               height: DesignTokens.Size.swipeActionCircle)
                                        .background(Circle().fill(action.tint))
                                        .scaleEffect(0.6 + 0.4 * progress)
                                        .opacity(progress)
                                        .frame(width: Self.touch, height: Self.touch)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(action.title)
                                .accessibilityIdentifier(action.identifier)
                            }
                        }
                        .padding(.horizontal, Self.inset)
                    }
                }
                .overlay {
                    // While open, a tap on the row closes the actions instead of opening it.
                    if box.revealed {
                        Color.clear
                            .contentShape(Rectangle())
                            .offset(x: offset)
                            .onTapGesture { swipes.close(id) }
                    }
                }
                .clipped()
                // A UIKit marker over the row's frame, for the list's pan to find it under the
                // finger (like `stableContextMenu`'s anchor). No per-row geometry reader in the
                // roster: the marker costs nothing while the list scrolls.
                .background(RowSwipeMarker(id: id, revealWidth: width, swipes: swipes))
        }
    }
}

/// The swipe-left gesture of a list's rows (the Agents list, herdrup#552; the prompt log): ONE
/// horizontal `UIPanGestureRecognizer` on the list's `UIScrollView`, like a table view's
/// swipe, rather than a gesture on every row.
///
/// A gesture on each row does not work in the roster: a SwiftUI `DragGesture` on the rows
/// never saw a swipe inside the ScrollView (CI run 40477652920). This pan is UIKit's alone:
/// SwiftUI's gesture graph never sees it, the scroll view's own pan runs beside it untouched,
/// and it begins only for a sideways swipe that starts on a row with actions. In the overlay
/// sidebar that swipe is the row's, never the sidebar's close drag (`startsOnRow(at:)`).
///
/// Not observable itself: each row observes its own `Box`, so a swipe redraws one row.
@MainActor
final class RowSwipeController: NSObject, UIGestureRecognizerDelegate {
    /// One row's swipe: how far the finger has moved it, and whether its actions are open.
    @Observable @MainActor
    final class Box {
        var drag: CGFloat = 0
        var revealed = false
    }

    private var boxes: [String: Box] = [:]
    /// The swipeable rows' markers now in a window.
    private let markers = NSHashTable<RowSwipeMarkerView>.weakObjects()
    private weak var scrollView: UIScrollView?
    private var pan: UIPanGestureRecognizer?
    /// The row under the pan in progress, and how wide its actions are.
    private var swiping: (id: String, revealWidth: CGFloat)?
    /// Whether the current drag has crossed the half-width reveal threshold (drives the haptic detent).
    private var crossedThreshold = false
    private let detentFeedback = UIImpactFeedbackGenerator(style: .light)

    private static var spring: Animation? {
        AppMotion.smooth(reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    /// The row's box, made on first use. A plain dictionary write: it invalidates nothing.
    func box(_ id: String) -> Box {
        if let box = boxes[id] { return box }
        let box = Box()
        boxes[id] = box
        return box
    }

    /// The scroll view's visible, uncovered viewport in its own bounds (excluding floating
    /// headers and bottom bars in `adjustedContentInset`), or `nil` when detached.
    private var visibleViewport: CGRect? {
        guard let scrollView, scrollView.window != nil else { return nil }
        return scrollView.bounds.inset(by: scrollView.adjustedContentInset)
    }

    /// Whether `marker` is mounted in a window and intersects the scroll view's visible,
    /// uncovered viewport (excluding floating headers and bottom bars in `adjustedContentInset`).
    private func isVisibleInScrollView(_ marker: RowSwipeMarkerView) -> Bool {
        guard marker.window != nil else { return false }
        guard let scrollView, let visible = visibleViewport else { return true }
        return visible.intersects(scrollView.convert(marker.bounds, from: marker))
    }

    /// Whether a visible row is being swiped or has its actions open: a sideways drag in the
    /// list is the rows' then (`SidebarSlide` leaves the overlay sidebar in place for it).
    /// Derived from mounted, visible markers so a row left open before a tab change or
    /// removal never locks the sidebar's close drag.
    var isEngaged: Bool {
        markers.allObjects.contains { marker in
            guard isVisibleInScrollView(marker) else { return false }
            if swiping?.id == marker.rowID { return true }
            guard let box = boxes[marker.rowID] else { return false }
            return box.revealed || box.drag != 0
        }
    }

    /// Whether `point`, in window coordinates (SwiftUI's `.global`), lies on a row with swipe
    /// actions inside the list's visible, uncovered scroll area: a drag starting there is the
    /// row's, so the overlay sidebar does not close.
    func startsOnRow(at point: CGPoint) -> Bool {
        row(at: point, in: nil) != nil
    }

    func add(_ marker: RowSwipeMarkerView) { markers.add(marker) }
    func remove(_ marker: RowSwipeMarkerView) { markers.remove(marker) }

    func close(_ id: String) {
        guard let box = boxes[id], box.revealed || box.drag != 0 else { return }
        withAnimation(Self.spring) {
            box.revealed = false
            box.drag = 0
        }
    }

    /// Puts the pan on the list's scroll view; called from the list's display-link sample, so
    /// it costs a pointer comparison per frame once attached.
    func attach(_ scrollView: UIScrollView) {
        guard scrollView !== self.scrollView else { return }
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        scrollView.addGestureRecognizer(pan)
        self.pan = pan
        self.scrollView = scrollView
    }

    /// The swipeable row under `point` (in `view`, or window coordinates when `view` is `nil`),
    /// restricted to the scroll view's visible, uncovered viewport so rows hidden behind a
    /// floating header or bottom tab bar cannot claim drags starting over chrome.
    private func row(at point: CGPoint, in view: UIView?) -> RowSwipeMarkerView? {
        if let scrollView, let visible = visibleViewport {
            guard visible.contains(scrollView.convert(point, from: view)) else { return nil }
        }
        return markers.allObjects.first { marker in
            marker.window != nil && marker.bounds.contains(marker.convert(point, from: view))
        }
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: pan.view).x
        switch pan.state {
        case .began:
            guard let view = pan.view, let marker = row(at: pan.location(in: view), in: view) else { return }
            let id = marker.rowID
            // One row open at a time, like Mail.
            for (other, box) in boxes where other != id && (box.revealed || box.drag != 0) {
                withAnimation(Self.spring) {
                    box.revealed = false
                    box.drag = 0
                }
            }
            swiping = (id, marker.revealWidth)
            let targetBox = box(id)
            crossedThreshold = targetBox.revealed
            detentFeedback.prepare()
            targetBox.drag = translation
        case .changed:
            guard let swipe = swiping else { return }
            let targetBox = box(swipe.id)
            targetBox.drag = translation
            let width = swipe.revealWidth
            let pastThreshold = (targetBox.revealed ? -width : 0) + translation < -width / 2
            if pastThreshold != crossedThreshold {
                crossedThreshold = pastThreshold
                if AppMotion.allowed {
                    detentFeedback.impactOccurred(intensity: 0.65)
                    detentFeedback.prepare()
                }
            }
        case .ended:
            guard let swipe = swiping else { return }
            let id = swipe.id, width = swipe.revealWidth
            swiping = nil
            crossedThreshold = false
            // Where a flick would carry the row, as SwiftUI's predictedEndTranslation does.
            let predicted = translation + pan.velocity(in: pan.view).x * 0.2
            let box = self.box(id)
            let shouldReveal = (box.revealed ? -width : 0) + predicted < -width / 2
            withAnimation(Self.spring) {
                box.revealed = shouldReveal
                box.drag = 0
            }
        case .cancelled, .failed:
            guard let id = swiping?.id else { return }
            swiping = nil
            crossedThreshold = false
            let box = self.box(id)
            withAnimation(Self.spring) { box.drag = 0 }
        default:
            break
        }
    }

    // MARK: UIGestureRecognizerDelegate

    /// Only a sideways swipe that starts on a row with actions: leftward to open it, either way
    /// on a row already open. A mostly vertical drag, or one off the rows, stays the list's.
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let pan, let view = pan.view else { return false }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) * 1.5,
              let marker = row(at: pan.location(in: view), in: view) else { return false }
        return velocity.x < 0 || boxes[marker.rowID]?.revealed == true
    }

    /// The scroll view's own pan is left exactly as it is.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === scrollView?.panGestureRecognizer
    }
}

/// Marks a swipeable row's frame in UIKit for `RowSwipeController`. It draws nothing, takes no
/// touches, and SwiftUI updates it only when the row's id or action width changes.
private struct RowSwipeMarker: UIViewRepresentable {
    let id: String
    let revealWidth: CGFloat
    let swipes: RowSwipeController

    func makeUIView(context: Context) -> RowSwipeMarkerView {
        let view = RowSwipeMarkerView()
        view.isUserInteractionEnabled = false
        view.swipes = swipes
        view.rowID = id
        view.revealWidth = revealWidth
        return view
    }

    func updateUIView(_ view: RowSwipeMarkerView, context: Context) {
        if view.rowID != id { view.rowID = id }
        if view.revealWidth != revealWidth { view.revealWidth = revealWidth }
    }
}

final class RowSwipeMarkerView: UIView {
    weak var swipes: RowSwipeController?
    var rowID = ""
    var revealWidth: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { swipes?.add(self) } else { swipes?.remove(self) }
    }
}
