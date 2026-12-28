import Observation
import SwiftUI
import HerdrKit

/// Shares per-pane hibernation / wake phases between `TerminalHomeView` (which owns the
/// `events.subscribe` status stream and `agent.list` refreshes) and kept-alive
/// `TerminalPaneContent` slots.
///
/// Observation is narrowed per `paneID` via an `@Observable` `Entry` box stored inside an
/// `@ObservationIgnored` map: reading `phase(for: paneID)` registers tracking ONLY on that
/// pane's entry, so another agent's hibernate/wake transition never re-renders hidden
/// kept-alive panes.
@MainActor
@Observable
final class PaneWakeStore {
    @MainActor
    @Observable
    fileprivate final class Entry {
        var phase: AgentWakePhase?
        init(phase: AgentWakePhase? = nil) { self.phase = phase }
    }

    @ObservationIgnored private var tracker = AgentWakeTracker()
    @ObservationIgnored private var entries: [String: Entry] = [:]

    func phase(for paneID: String, fallback info: AgentInfo? = nil) -> AgentWakePhase {
        let entry = entry(for: paneID)
        if let tracked = entry.phase { return tracked }
        return AgentWakeTracker.fallbackPhase(for: info)
    }

    func sync(agent: AgentInfo) {
        applyMutation { $0.sync(agent: agent) }
    }

    func sync(agents: [AgentInfo]) {
        applyMutation { $0.sync(agents: agents) }
    }

    func receive(_ line: AgentStatusStreamLine) {
        applyMutation { _ = $0.apply(line) }
    }

    func beginWake(paneID: String, sinceUnixMs: UInt64? = nil) {
        applyMutation { $0.beginWake(paneID: paneID, sinceUnixMs: sinceUnixMs) }
    }

    func failWake(paneID: String, error: String, attempts: Int? = nil) {
        applyMutation { $0.failWake(paneID: paneID, error: error, attempts: attempts) }
    }

    private func entry(for paneID: String) -> Entry {
        if let existing = entries[paneID] { return existing }
        let created = Entry(phase: tracker.phases[paneID])
        entries[paneID] = created
        return created
    }

    private func applyMutation(_ mutate: (inout AgentWakeTracker) -> Void) {
        let previous = tracker
        var next = tracker
        mutate(&next)
        let changed = next.changedPaneIDs(from: previous)
        guard !changed.isEmpty else { return }
        tracker = next
        for paneID in changed {
            if let entry = entries[paneID] {
                let updated = next.phases[paneID]
                if entry.phase != updated {
                    entry.phase = updated
                }
            }
        }
    }
}

/// Shares per-pane live `AgentInfo` between `TerminalHomeView` (which owns the
/// `events.subscribe` status stream and `agent.list` refreshes) and kept-alive
/// `TerminalPaneContent` slots.
///
/// Observation is narrowed per `paneID` via an `@Observable` `Entry` box stored inside an
/// `@ObservationIgnored` map: reading `agent(for: paneID)` registers tracking ONLY on that
/// pane's entry, so another agent's status transition never re-renders hidden kept-alive panes.
@MainActor
@Observable
final class PaneAgentStore {
    @MainActor
    @Observable
    fileprivate final class Entry {
        var agent: AgentInfo?
        init(agent: AgentInfo? = nil) { self.agent = agent }
    }

    @ObservationIgnored private var tracker = AgentPaneTracker()
    @ObservationIgnored private var entries: [String: Entry] = [:]

    func agent(for paneID: String) -> AgentInfo? {
        entry(for: paneID).agent
    }

    func sync(agent: AgentInfo) {
        applyMutation { $0.sync(agent: agent) }
    }

    func sync(agents: [AgentInfo]) {
        applyMutation { $0.sync(agents: agents) }
    }

    private func entry(for paneID: String) -> Entry {
        if let existing = entries[paneID] { return existing }
        let created = Entry(agent: tracker.agent(for: paneID))
        entries[paneID] = created
        return created
    }

    private func applyMutation(_ mutate: (inout AgentPaneTracker) -> Void) {
        let previous = tracker
        var next = tracker
        mutate(&next)
        let changed = next.changedPaneIDs(from: previous)
        guard !changed.isEmpty else { return }
        tracker = next
        for paneID in changed {
            if let entry = entries[paneID] {
                let updated = next.agent(for: paneID)
                if entry.agent != updated {
                    entry.agent = updated
                }
            }
        }
    }
}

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
    /// Optional opener for a newly created shell terminal from a pane's More menu.
    var onOpenTerminal: ((SessionTerminal) -> Void)? = nil
    /// Opens Settings directly on the Voice page (e.g. from the Listen setup notice).
    var onOpenVoiceSettings: (() -> Void)? = nil
    /// The home's plain-shell terminal list and the right toolbar's machine scope. Plain
    /// values compared by `PaneKeepAliveSlot`, never environment values: this container is
    /// rebuilt on every keyboard frame, and a hidden pane must not redraw with it.
    var sessionTerminals: SessionTerminalsStore? = nil
    var agentGroups: AgentGroupsStore? = nil
    var toolsMachineScope: String = ""
    /// Whether the overlay sidebar owns the window's leading edge, so the front pane must not
    /// run its own `EdgeSwipeBack`. A plain value compared by `PaneKeepAliveSlot`, never an
    /// environment value: this container is rebuilt on every keyboard frame.
    var sidebarOwnsLeadingEdge = false
    var ordinaryHerdr = false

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
                    onOpenTerminal: onOpenTerminal,
                    onOpenVoiceSettings: onOpenVoiceSettings,
                    sessionTerminals: sessionTerminals,
                    agentGroups: agentGroups,
                    toolsMachineScope: toolsMachineScope,
                    sidebarOwnsLeadingEdge: sidebarOwnsLeadingEdge,
                    ordinaryHerdr: ordinaryHerdr)
                    .equatable()
                    // STABLE identity — the pane id, NEVER a swipe-varying `currentID`. So a
                    // swipe or an LRU reorder flips visibility without giving the subtree a new
                    // identity (which would dismantle it and re-stream from a cold handshake).
                    .id(slot.paneID)
                    .opacity(isForeground ? 1 : 0)
                    .allowsHitTesting(isForeground)
                    // A hidden pane keeps its layout when a keyboard opens for something else
                    // (the agent search above it): relaying out every warm chat and terminal
                    // on each keyboard frame is work no one sees.
                    .ignoresSafeArea(.keyboard, edges: isForeground ? [] : .all)
                    .zIndex(isForeground ? 1 : 0)
                    // Inactive warm panes do not participate in accessibility navigation.
                    .accessibilityHidden(!isForeground)
            }
        }
        .environment(\.panePromptLogOpener, promptLogOpener)
    }
}

private struct PanePromptLogKey: EnvironmentKey {
    static let defaultValue: PromptLogOpener? = nil
}

private extension EnvironmentValues {
    var panePromptLogOpener: PromptLogOpener? {
        get { self[PanePromptLogKey.self] }
        set { self[PanePromptLogKey.self] = newValue }
    }
}

/// Only the clock needs the current roster to resolve a prompt's live destination.
/// Keep it up to date even when the enclosing pane skips a roster-only update.
struct PanePromptLogButton: View {
    let store: PromptLogStore
    let client: HerdrClient
    @Environment(\.panePromptLogOpener) private var opener

    var body: some View {
        if let opener {
            PromptLogToolbarButton(store: store, client: client, opener: opener,
                                   inSectionBar: false, identifier: "pane-prompt-log-button")
        }
    }
}

/// A roster publication creates fresh closures even for the unchanged front pane.
/// Close writes through the home's state; navigation also captures the slot's
/// sibling snapshot. A re-open with a different snapshot must replace that closure.
private struct PaneKeepAliveSlot: View, Equatable {
    let client: HerdrClient
    let slot: PaneSlot
    let isForeground: Bool
    let onNavigate: (Int) -> Void
    let onClose: () -> Void
    let promptLog: PromptLogStore?
    let onOpenTerminal: ((SessionTerminal) -> Void)?
    let onOpenVoiceSettings: (() -> Void)?
    let sessionTerminals: SessionTerminalsStore?
    let agentGroups: AgentGroupsStore?
    let toolsMachineScope: String
    let sidebarOwnsLeadingEdge: Bool
    let ordinaryHerdr: Bool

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
            onOpenTerminal: onOpenTerminal,
            onOpenVoiceSettings: onOpenVoiceSettings,
            sessionTerminals: sessionTerminals,
            agentGroups: agentGroups,
            toolsMachineScope: toolsMachineScope,
            sidebarOwnsLeadingEdge: sidebarOwnsLeadingEdge,
            ordinaryHerdr: ordinaryHerdr)
    }

    nonisolated static func == (lhs: PaneKeepAliveSlot, rhs: PaneKeepAliveSlot) -> Bool {
        MainActor.assumeIsolated {
            lhs.isForeground == rhs.isForeground
                && lhs.slot.paneID == rhs.slot.paneID
                && lhs.slot.siblings == rhs.slot.siblings
                && lhs.slot.title == rhs.slot.title
                && lhs.slot.agent == rhs.slot.agent
                && lhs.slot.initialReply == rhs.slot.initialReply
                && lhs.client === rhs.client
                && lhs.promptLog === rhs.promptLog
                && (lhs.onOpenTerminal != nil) == (rhs.onOpenTerminal != nil)
                && (lhs.onOpenVoiceSettings != nil) == (rhs.onOpenVoiceSettings != nil)
                && lhs.sessionTerminals === rhs.sessionTerminals
                && lhs.agentGroups === rhs.agentGroups
                && lhs.toolsMachineScope == rhs.toolsMachineScope
                && lhs.sidebarOwnsLeadingEdge == rhs.sidebarOwnsLeadingEdge
                && lhs.ordinaryHerdr == rhs.ordinaryHerdr
        }
    }
}
