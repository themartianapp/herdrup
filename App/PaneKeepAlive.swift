import SwiftUI
import HerdrKit

/// One open terminal in the keep-alive container. This is the OPEN CONTEXT captured when a
/// pane is opened — NOT a cached object: the live stream, SwiftTerm emulator, and per-pane
/// `@State` all live inside the mounted `TerminalPaneContent`, which is never torn down while
/// its slot exists. Identity is the pane id, so `ForEach` never remounts a slot when the LRU
/// list is reordered or another pane is fronted.
struct PaneSlot: Identifiable {
    let paneID: String
    let title: String
    let agent: AgentInfo?
    /// A spawn pre-fill (the new-agent task) for the pane it opened; "" for list/Terminal-tab
    /// opens. Siblings carry "" too, so a pre-fill never leaks to a neighbour.
    let initialReply: String
    /// The ordered agents this pane can swipe-page through (snapshot at open time).
    let siblings: [AgentInfo]
    var id: String { paneID }
}

/// Hosts the recently-opened terminal panes MOUNTED but hidden, so reopening — and swiping
/// between them — is instant: nothing is torn down or re-streamed. Exactly one slot is the
/// FRONT (visible, interactive, holding the PTY width-lock); the rest sit at opacity 0 with
/// hit-testing disabled, their stream still warm and their lock released once a short grace
/// has passed (`TerminalSizeClaim.hiddenGraceNanos`). A slot left hidden for longer is parked
/// (`LiveTerminalView.Coordinator.parkGraceNanos`): its stream stops and its scrollback is
/// freed, and fronting it re-seeds it. Opening/paging just changes which slot is front.
///
/// It lives INSIDE `TerminalHomeView`, which is the point: a reconnect bumps the view's
/// `.id(session)` and dismantles every mounted pane (each `Coordinator.stop()` closing its
/// stream) for free — no manual "drop panes on reconnect" bookkeeping.
struct PaneKeepAliveContainer: View {
    let client: HerdrClient
    let slots: [PaneSlot]
    let frontID: String?
    /// Whether this container is the ON-SCREEN context (not hidden behind another tab/screen).
    /// The shared home tree keeps this container mounted when Settings or Gram is selected,
    /// in either size class. Only the front slot in the presented container may expose
    /// controls, take key focus, or hold the PTY width-lock.
    let isPresented: Bool
    /// Back out of the fronted pane to the list (header chevron / left-edge swipe).
    let onClose: () -> Void
    /// Swipe to the prev/next agent: (the slot the swipe came from, ±1).
    let onNavigate: (PaneSlot, Int) -> Void
    /// Optional prompt log store & navigation for the pane header capsule clock button.
    var promptLog: PromptLogStore? = nil
    var promptLogOpener: PromptLogOpener? = nil

    var body: some View {
        ZStack {
            ForEach(slots) { slot in
                // Foreground = the front slot AND the container is actually on screen. The
                // `isPresented` term is what stops a hidden-behind-Settings pane (iPad/Mac,
                // frontID still set) from holding key focus + the PTY width-lock.
                let isForeground = slot.paneID == frontID && isPresented
                PaneKeepAliveSlot(
                    client: client,
                    slot: slot,
                    isForeground: isForeground,
                    onNavigate: { onNavigate(slot, $0) },
                    onClose: onClose,
                    promptLog: promptLog,
                    promptLogOpener: promptLogOpener)
                    .equatable()
                    // STABLE identity — the pane id, NEVER a swipe-varying `currentID`. So a
                    // swipe or an LRU reorder flips visibility without giving the subtree a new
                    // identity (which would dismantle it and re-stream from a cold handshake).
                    .id(slot.paneID)
                    .opacity(isForeground ? 1 : 0)
                    .allowsHitTesting(isForeground)
                    .zIndex(isForeground ? 1 : 0)
                    // Inactive warm panes do not participate in accessibility navigation.
                    .accessibilityHidden(!isForeground)
            }
        }
    }
}

/// One mounted pane, compared before it is drawn again. The home re-renders on every roster
/// publication and hands the container fresh closures and a fresh prompt-log opener, which
/// SwiftUI cannot compare, so every hidden pane's `TerminalPaneContent` re-rendered with the
/// list. A hidden pane whose own inputs did not change is skipped: its closures write the
/// home's `@State` through storage, so the copies it keeps act the same, and it cannot be
/// touched while hidden. The front pane is never skipped, as before, and a pane coming to
/// the front or going back draws with the current inputs.
private struct PaneKeepAliveSlot: View, Equatable {
    let client: HerdrClient
    let slot: PaneSlot
    let isForeground: Bool
    let onNavigate: (Int) -> Void
    let onClose: () -> Void
    let promptLog: PromptLogStore?
    let promptLogOpener: PromptLogOpener?

    var body: some View {
        TerminalPaneContent(
            client: client,
            paneID: slot.paneID,
            title: slot.title,
            agent: slot.agent,
            initialReply: slot.initialReply,
            isForeground: isForeground,
            onNavigate: onNavigate,
            onClose: onClose,
            promptLog: promptLog,
            promptLogOpener: promptLogOpener)
    }

    nonisolated static func == (lhs: PaneKeepAliveSlot, rhs: PaneKeepAliveSlot) -> Bool {
        MainActor.assumeIsolated {
            guard !lhs.isForeground, !rhs.isForeground else { return false }
            return lhs.slot.paneID == rhs.slot.paneID
                && lhs.slot.title == rhs.slot.title
                && lhs.slot.agent == rhs.slot.agent
                && lhs.slot.initialReply == rhs.slot.initialReply
                && lhs.client === rhs.client
                && lhs.promptLog === rhs.promptLog
        }
    }
}
