import UIKit

/// The scroll view owns the tail offset; row anchors remain ScrollViewReader's job.
/// A weak reference avoids retaining a kept-alive pane after its owner removes it.
@MainActor
final class ChatScrollPosition {
    weak var view: UIScrollView?
    private var gliding = false
    private var glideGeneration: UInt64 = 0

    private var bottomOffset: CGFloat? {
        guard let view else { return nil }
        return max(-view.adjustedContentInset.top,
                   view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
    }

    var isAtBottom: Bool {
        guard let view, let bottomOffset else { return false }
        return view.contentOffset.y >= bottomOffset - 8
    }

    /// Points from the current offset to the tail, or nil before the scroll view is known.
    var distanceFromBottom: CGFloat? {
        guard let view, let bottomOffset else { return nil }
        return max(0, bottomOffset - view.contentOffset.y)
    }

    /// The chat's vertical scroll offset, or nil before the scroll view is known. The up arrow
    /// compares it with where its last jump settled (`TranscriptPreviousMine.LastJump`).
    var offset: CGFloat? { view?.contentOffset.y }

    /// The height of everything the chat has drawn, or nil before the scroll view is known. An
    /// offset that moves with it moved for layout, not for the reader (`TranscriptPreviousMine.Settle`).
    var contentHeight: CGFloat? { view?.contentSize.height }

    func jumpToLatest() {
        gliding = false
        glideGeneration &+= 1
        guard let view, let bottomOffset, abs(view.contentOffset.y - bottomOffset) > 0.5 else { return }
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: bottomOffset), animated: false)
    }

    /// Shifts the vertical scroll offset by `delta` without animation (clamped to scrollable
    /// bounds) so content growing above the viewport does not move the text the reader reads.
    func adjustOffset(by delta: CGFloat) {
        guard abs(delta) > 0.5, let view, let bottomOffset else { return }
        let minY = -view.adjustedContentInset.top
        let target = min(max(view.contentOffset.y + delta, minY), bottomOffset)
        guard abs(view.contentOffset.y - target) > 0.5 else { return }
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: target), animated: false)
    }

    /// Stops an in-flight programmatic glide (`glideToLatest` / `animateToLatest`) where it
    /// visually stands, so the reader's scroll or a bubble resize wins instead of snapping to the end.
    func stopGlide() {
        guard gliding, let view else { return }
        gliding = false
        glideGeneration &+= 1
        let visualOrigin = view.layer.presentation()?.bounds.origin ?? view.contentOffset
        for key in view.layer.animationKeys() ?? [] where key.hasPrefix("bounds") {
            view.layer.removeAnimation(forKey: key)
        }
        let inset = view.adjustedContentInset
        let maxY = bottomOffset ?? -inset.top
        let clampedY = min(max(visualOrigin.y, -inset.top), maxY)
        if abs(view.contentOffset.y - clampedY) > 0.5 {
            view.setContentOffset(CGPoint(x: view.contentOffset.x, y: clampedY), animated: false)
        }
    }

    /// Stops an in-flight fling deceleration immediately so a programmatic prompt jump is not
    /// fought by residual momentum or snapped back when deceleration ends.
    func stopDeceleration() {
        guard let view, view.isDecelerating else { return }
        view.setContentOffset(view.contentOffset, animated: false)
    }

    /// The tail follow right after a Chat send: the offset springs to the tail on the new
    /// bubble's spring (`ChatSendMotion`), so the list and the bubble move together. The model
    /// offset is final at once, so the next sample finds nothing to do unless the tail moved
    /// again (the composer shrinking under it), and then the glide carries on from where it is.
    func glideToLatest() {
        guard let view, let bottomOffset, abs(view.contentOffset.y - bottomOffset) > 0.5 else { return }
        gliding = true
        glideGeneration &+= 1
        let gen = glideGeneration
        UIView.animate(springDuration: ChatSendMotion.scrollSpringDuration,
                       bounce: ChatSendMotion.scrollSpringBounce,
                       options: [.allowUserInteraction, .beginFromCurrentState],
                       animations: {
            view.contentOffset = CGPoint(x: view.contentOffset.x, y: bottomOffset)
        }, completion: { [weak self] _ in
            Task { @MainActor in
                guard let self, self.glideGeneration == gen else { return }
                self.gliding = false
            }
        })
    }

    /// Centres `rect` (window coordinates, as SwiftUI's `.global` frames are) in the visible
    /// part of the scroll view, clamped to its scrollable range. The search reveal: on iOS 27
    /// `ScrollViewProxy.scrollTo` no longer moves the chat to a result's id inside a row.
    /// False when there is no scroll view yet.
    @discardableResult
    func reveal(_ rect: CGRect) -> Bool {
        guard let view, view.window != nil, let bottomOffset else { return false }
        let target = view.convert(rect, from: nil)
        let inset = view.adjustedContentInset
        let visibleHeight = view.bounds.height - inset.top - inset.bottom
        let centred = target.midY - inset.top - visibleHeight / 2
        let offset = min(max(centred, -inset.top), bottomOffset)
        guard abs(view.contentOffset.y - offset) > 0.5 else { return true }
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: offset), animated: false)
        return true
    }

    /// Scrolls up until the top of `rect` (window coordinates) sits `margin` below the top of
    /// the visible part, when it would otherwise be above it: now, or once the chat is at its
    /// tail when `atTail` (a chat following its latest row is about to go there). True when
    /// it moved the chat.
    @discardableResult
    func revealTop(_ rect: CGRect, margin: CGFloat, atTail: Bool) -> Bool {
        guard let view, view.window != nil, let bottomOffset else { return false }
        let inset = view.adjustedContentInset
        let wanted = max(view.convert(rect, from: nil).minY - inset.top - margin, -inset.top)
        guard wanted < (atTail ? bottomOffset : view.contentOffset.y) - 0.5 else { return false }
        view.setContentOffset(CGPoint(x: view.contentOffset.x, y: wanted), animated: false)
        return true
    }

    /// The jump button's glide to the tail. From more than two screens away it first snaps to
    /// one screen above the tail, so the glide is always one screen long. The model offset is
    /// final at once, so `isAtBottom` holds immediately and the per-tick `jumpToLatest` finds
    /// nothing to do instead of fighting the animation. Reduce Motion jumps.
    func animateToLatest() {
        guard let view, let bottomOffset, abs(view.contentOffset.y - bottomOffset) > 0.5 else { return }
        guard !UIAccessibility.isReduceMotionEnabled else { return jumpToLatest() }
        // Stops a fling still decelerating, which would otherwise carry on against the glide.
        view.setContentOffset(view.contentOffset, animated: false)
        if bottomOffset - view.contentOffset.y > 2 * view.bounds.height {
            view.setContentOffset(CGPoint(x: view.contentOffset.x, y: bottomOffset - view.bounds.height), animated: false)
        }
        gliding = true
        glideGeneration &+= 1
        let gen = glideGeneration
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: {
            view.contentOffset = CGPoint(x: view.contentOffset.x, y: bottomOffset)
        }, completion: { [weak self] _ in
            Task { @MainActor in
                guard let self, self.glideGeneration == gen else { return }
                self.gliding = false
            }
        })
    }
}
