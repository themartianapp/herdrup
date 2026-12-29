import HerdrKit
import SwiftUI
import UIKit

// Sending a prompt in Chat and opening or closing an agent folder (owner request 2026-11-03;
// spec: fleet-tools state herdr-round5-20261029/motion-spec-send-folders.md). Herdrup Desktop
// draws the same motion from the same values. Presentation only: the prompt is sent and the
// folder state saved in the frame of the tap, whatever these animations do afterwards.

/// Whether these motions run at all. False in the DEBUG desktop-reference mock, under
/// `HERDR_DESKTOPREF_CAPTURE`, whose screenshots need every row at rest, and in UI tests
/// (`UITestMotion.off`): those already run with animations disabled (`RootView`), and a
/// transition's own animation would slip past that.
private let sendFolderMotionAllowed: Bool = {
    #if DEBUG
    return !DesktopReferenceMock.holdsStill && !UITestMotion.off
        && UITestConfig.environment["HERDR_DESKTOPREF_CAPTURE"] != "1"
    #else
    return true
    #endif
}()

enum ChatSendMotion {
    /// The new outgoing bubble's entrance, the scroll that carries the list with it, and the
    /// composer's shrink when the send clears it.
    static let bubbleSpring = Animation.spring(response: 0.32, dampingFraction: 0.86)
    /// `bubbleSpring` for UIKit's scroll offset: a response of 0.32 s is a 0.32 s spring
    /// duration, and a damping fraction of 0.86 is a bounce of 0.14.
    static let scrollSpringDuration: TimeInterval = 0.32
    static let scrollSpringBounce: CGFloat = 0.14
    /// How long after a send the tail follow springs instead of jumping: until the bubble's
    /// row has been laid out and the spring has settled.
    static let scrollGlideWindow: CFTimeInterval = 0.6
    /// The Send press: down to this scale in 60 ms (ease-out), then a spring back to 1.
    static let pressScale: CGFloat = 0.88

    /// The bubble's entrance; under Reduce Motion a 120 ms cross-fade.
    static func bubble(reduceMotion: Bool) -> Animation? {
        guard sendFolderMotionAllowed else { return nil }
        return reduceMotion ? .easeInOut(duration: 0.12) : bubbleSpring
    }

    /// Clears a Chat composer for a send. The text changes at once (nothing animates it);
    /// the card's resize reads the transaction (`composerResize`) and shrinks on the bubble's
    /// spring. `inChat` false (a Terminal send) clears exactly as before.
    @MainActor
    static func clearComposer(inChat: Bool, _ clear: () -> Void) {
        var transaction = Transaction()
        transaction.clearsForChatSend = inChat
        withTransaction(transaction, clear)
    }

    /// The composer card's resize animation: the bubble's spring when the change is a Chat
    /// send clearing it (`clearComposer`), else the card's own `otherwise`. Reduce Motion and
    /// the reference mock keep the card's own.
    static func composerResize(_ transaction: Transaction, reduceMotion: Bool,
                               otherwise: Animation?) -> Animation? {
        guard transaction.clearsForChatSend, sendFolderMotionAllowed, !reduceMotion else { return otherwise }
        return bubbleSpring
    }

    /// Whether the tail follow springs after a send (`ChatScrollPosition.glideToLatest`).
    /// Reduce Motion keeps today's jump.
    static func scrollGlides(reduceMotion: Bool) -> Bool {
        sendFolderMotionAllowed && !reduceMotion
    }

    /// The outgoing bubble rises from 14 pt lower at 0.96 scale (anchored bottom-trailing,
    /// where it lands) while it fades in; under Reduce Motion it only fades. It leaves without
    /// motion: the transcript's own copy of the prompt takes its place.
    static func bubbleTransition(reduceMotion: Bool) -> AnyTransition {
        guard sendFolderMotionAllowed else { return .identity }
        let entrance: AnyTransition = reduceMotion
            ? .opacity
            : .opacity
                .combined(with: .offset(y: 14))
                .combined(with: .scale(scale: 0.96, anchor: .bottomTrailing))
        return .asymmetric(insertion: entrance, removal: .identity)
    }

    /// The bubble's delivery line cross-fades when the server answers; nothing moves.
    static var receipt: Animation? {
        sendFolderMotionAllowed ? .easeInOut(duration: 0.15) : nil
    }

    /// A send the composer accepted locally: the light impact, and whether the Send slot
    /// plays its press (`ChatSendPress`). Under Reduce Motion neither happens.
    @MainActor
    static func acceptSend(reduceMotion: Bool) -> Bool {
        guard sendFolderMotionAllowed, !reduceMotion else { return false }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }
}

private struct ChatSendClearKey: TransactionKey {
    static let defaultValue = false
}

extension Transaction {
    /// The change is a Chat send clearing the composer (`ChatSendMotion.clearComposer`).
    var clearsForChatSend: Bool {
        get { self[ChatSendClearKey.self] }
        set { self[ChatSendClearKey.self] = newValue }
    }
}

/// The Send press, on the composer's trailing action slot rather than the Send button:
/// clearing the composer swaps Send for Saved Prompts in the same frame, so the press plays at
/// the tap's place on whatever stands there. The slot must be one stable container (not a
/// `Group`) so the press survives that swap.
struct ChatSendPress: ViewModifier {
    /// Counts accepted sends; each change plays the press once.
    let trigger: Int

    func body(content: Content) -> some View {
        content.phaseAnimator([1, ChatSendMotion.pressScale], trigger: trigger) { view, scale in
            view.scaleEffect(scale)
        } animation: { scale in
            scale < 1 ? .easeOut(duration: 0.06) : .spring(duration: 0.1, bounce: 0.25)
        }
    }
}

enum AgentFolderMotion {
    /// Opening: the rows' space grows and the rows below move down on this spring.
    static let open = Animation.spring(response: 0.30, dampingFraction: 0.9)
    /// Closing: faster, no stagger; the rows fade out together while the space collapses.
    static let close = Animation.spring(response: 0.24, dampingFraction: 1.0)
    /// Each revealed row starts this much later than the one above it…
    static let stagger: Double = 0.018
    /// …up to this many rows; the rest appear with the last of them.
    static let staggerRows = 6

    /// The tap's animation. Under Reduce Motion the height changes at once (nil).
    static func toggle(opening: Bool, reduceMotion: Bool) -> Animation? {
        guard sendFolderMotionAllowed, !reduceMotion else { return nil }
        return opening ? open : close
    }

    /// Whether a tap that opens a folder reveals its rows (`memberTransition`).
    static var reveals: Bool { sendFolderMotionAllowed }

    /// The chevron turns 0° ↔ 90° in 200 ms; under Reduce Motion it switches.
    static func chevron(reduceMotion: Bool) -> Animation? {
        guard sendFolderMotionAllowed, !reduceMotion else { return nil }
        return .easeInOut(duration: 0.2)
    }

    /// Where each agent of the folder being revealed sits in it, by list item id.
    static func revealPositions(_ items: [AgentListItem], folderID: String?) -> [String: Int] {
        guard let folderID else { return [:] }
        var positions: [String: Int] = [:]
        for item in items {
            if case let .agent(_, _, folder) = item, folder == folderID { positions[item.id] = positions.count }
        }
        return positions
    }

    /// An agent row under an open folder. `revealPosition` is its place in a folder a tap is
    /// opening now: it fades in sliding down 6 pt, 18 ms after the row above it (under Reduce
    /// Motion a 120 ms fade, the space already there). It leaves by fading while the close
    /// spring collapses its space; under Reduce Motion at once, with the space.
    /// Any other insertion keeps SwiftUI's default fade.
    static func memberTransition(revealPosition: Int?, reduceMotion: Bool) -> AnyTransition {
        guard sendFolderMotionAllowed else { return .identity }
        let insertion: AnyTransition
        if let revealPosition {
            if reduceMotion {
                insertion = AnyTransition.opacity.animation(.easeInOut(duration: 0.12))
            } else {
                let delay = Double(min(revealPosition, staggerRows - 1)) * stagger
                insertion = AnyTransition.opacity.combined(with: .offset(y: -6)).animation(open.delay(delay))
            }
        } else {
            insertion = .opacity
        }
        return .asymmetric(insertion: insertion, removal: reduceMotion ? .identity : .opacity)
    }
}

/// The status board growing out of the status line and folding back into it, matching desktop
/// `chatStatus.ts` (`SPEC.boardOpen` / `SPEC.boardClose`). Reduce Motion keeps a plain fade.
enum ChatBoardMotion {
    static var allowed: Bool { sendFolderMotionAllowed }
    /// Opening: 0.38 s smooth curve with no bounce.
    static let open = Animation.smooth(duration: 0.38)
    /// Closing: 0.18 s ease-out.
    static let close = Animation.easeOut(duration: 0.18)
    /// Cards follow from the bottom up, 35 ms apart.
    static let stagger: Double = 0.035

    static func toggle(opening: Bool, reduceMotion: Bool) -> Animation? {
        guard sendFolderMotionAllowed else { return nil }
        if reduceMotion { return .easeInOut(duration: 0.12) }
        return opening ? open : close
    }

    static func boardTransition(reduceMotion: Bool) -> AnyTransition {
        guard sendFolderMotionAllowed else { return .identity }
        if reduceMotion { return .opacity }
        let insertion = AnyTransition.opacity
            .combined(with: .offset(y: 16))
            .combined(with: .scale(scale: 0.97, anchor: .bottom))
        let removal = AnyTransition.opacity
            .combined(with: .offset(y: 10))
            .combined(with: .scale(scale: 0.98, anchor: .bottom))
        return .asymmetric(insertion: insertion, removal: removal)
    }
}

/// Staggers each card inside the status board from the bottom up when the board opens.
struct ChatBoardCardEntrance: ViewModifier {
    let fromBottom: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared: Bool

    init(fromBottom: Int) {
        self.fromBottom = fromBottom
        _appeared = State(initialValue: !ChatBoardMotion.allowed)
    }

    func body(content: Content) -> some View {
        let still = !ChatBoardMotion.allowed || reduceMotion
        content
            .opacity(still || appeared ? 1 : 0)
            .offset(y: still || appeared ? 0 : 12)
            .onAppear {
                guard !still, !appeared else { return }
                let delay = Double(max(fromBottom, 0)) * ChatBoardMotion.stagger
                withAnimation(ChatBoardMotion.open.delay(delay)) {
                    appeared = true
                }
            }
    }
}

/// Motion for agent messages and answers arriving while a chat is open, matching desktop
/// `chatMotion.ts` (`SPEC.arrive`). Reuses `ChatSendMotion.bubbleSpring` (0.32 s).
enum ChatArrivalMotion {
    static var allowed: Bool { sendFolderMotionAllowed }
    /// Each arriving piece starts 55 ms after the one before it, up to 6 staggered.
    static let stagger: Double = 0.055
    static let maxStaggered = 6

    static func animation(order: Int, reduceMotion: Bool) -> Animation? {
        guard sendFolderMotionAllowed else { return nil }
        if reduceMotion { return .easeInOut(duration: 0.12) }
        let delay = Double(min(max(order, 0), maxStaggered)) * stagger
        return ChatSendMotion.bubbleSpring.delay(delay)
    }
}

enum ChatArrivalKind {
    /// Sender avatar popping in from 0.5 scale.
    case avatar
    /// Agent message stack rising 12 pt from 0.96 scale anchored bottom-leading.
    case message
    /// Agent's own answer rising 10 pt with opacity.
    case answer
}

/// Animates an arriving row's own content once on mount; rows without an arrival order
/// (opening a chat, loading older messages, background return, redraws) start at rest.
struct ChatArrivalModifier: ViewModifier {
    let order: Int?
    let kind: ChatArrivalKind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared: Bool

    init(order: Int?, kind: ChatArrivalKind) {
        self.order = order
        self.kind = kind
        _appeared = State(initialValue: order == nil || !ChatArrivalMotion.allowed)
    }

    func body(content: Content) -> some View {
        let active = order != nil && ChatArrivalMotion.allowed
        let settled = !active || appeared
        let offsetY: CGFloat = {
            guard !settled, !reduceMotion else { return 0 }
            switch kind {
            case .avatar: return 0
            case .message: return 12
            case .answer: return 10
            }
        }()
        let scale: CGFloat = {
            guard !settled, !reduceMotion else { return 1 }
            switch kind {
            case .avatar: return 0.5
            case .message: return 0.96
            case .answer: return 1
            }
        }()
        let anchor: UnitPoint = kind == .message ? .bottomLeading : .center

        content
            .opacity(settled ? 1 : 0)
            .scaleEffect(scale, anchor: anchor)
            .offset(y: offsetY)
            .onAppear {
                guard let order, ChatArrivalMotion.allowed, !appeared else { return }
                withAnimation(ChatArrivalMotion.animation(order: order, reduceMotion: reduceMotion)) {
                    appeared = true
                }
            }
    }
}

/// Opening ("Show more") and folding ("Show less") an agent message bubble, matching desktop
/// `motion.ts` (`SPEC.unfold` / `SPEC.fold`). Reduce Motion keeps a fade only.
enum ChatBubbleMotion {
    static var allowed: Bool { sendFolderMotionAllowed }
    /// Growing to the whole text: 0.34 s cubic-bezier(0.32, 0.72, 0, 1).
    static let unfoldDuration: TimeInterval = 0.34
    static let unfold = Animation.timingCurve(0.32, 0.72, 0, 1, duration: unfoldDuration)
    /// Folding back: 0.22 s cubic-bezier(0.4, 0, 0.2, 1).
    static let foldDuration: TimeInterval = 0.22
    static let fold = Animation.timingCurve(0.4, 0, 0.2, 1, duration: foldDuration)
    /// Reduce Motion cross-fade.
    static let fade = Animation.easeInOut(duration: 0.12)

    /// Height animation for opening/folding a bubble; nil under Reduce Motion or when motion is off.
    static func height(opening: Bool, reduceMotion: Bool) -> Animation? {
        guard sendFolderMotionAllowed, !reduceMotion else { return nil }
        return opening ? unfold : fold
    }
}

/// Under Reduce Motion, fades a bubble's text in when it opens or folds without animating its
/// height. Under full motion or when motion is off, does nothing.
struct ChatBubbleFadeModifier: ViewModifier {
    let shownFull: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opacity: Double = 1

    func body(content: Content) -> some View {
        content
            .opacity(opacity)
            .onChange(of: shownFull) { _, _ in
                guard ChatBubbleMotion.allowed, reduceMotion else { return }
                opacity = 0
                withAnimation(ChatBubbleMotion.fade) {
                    opacity = 1
                }
            }
    }
}
