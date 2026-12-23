import Foundation

/// The four tabs of the right-hand chat tools panel.
public enum ChatTool: String, CaseIterable, Equatable, Hashable, Sendable {
    case preview = "Preview"
    case terminal = "Terminal"
    case prompts = "Prompts"
    case files = "Files"
}

/// Identifies one agent pane on one machine/session so two machines with the same
/// pane id (e.g. `w1:p1`) never collide.
public struct ChatToolsAgentKey: Hashable, Sendable {
    public let machine: String
    public let paneID: String

    public init(machine: String, paneID: String) {
        self.machine = machine
        self.paneID = paneID
    }
}

/// Availability of the shared-shell list (`pane.list`) when resolving a remembered side terminal.
public enum SideTerminalListState: Equatable, Sendable {
    /// `pane.list` has not completed yet.
    case pending
    /// The latest `pane.list` refresh failed; `known` holds any shells already observed earlier.
    case failed(known: Set<String>)
    /// `pane.list` succeeded with the authoritative set of live shared shell pane IDs.
    case loaded(Set<String>)
    /// Shared terminals are not supported on this server or for this viewer.
    case unsupported
}

/// Outcome of resolving a remembered side-panel terminal against `SideTerminalListState`.
public enum SideTerminalResolution: Equatable, Sendable {
    /// Show the agent's own terminal (`selected == nil`).
    case agent
    /// Show the confirmed live shared shell (`selected == paneID`).
    case shell(String)
    /// Keep waiting for `pane.list` without dropping the remembered shell or routing keys to the agent.
    case awaitingList(String)
    /// The authoritative list confirmed a remembered shell is gone (or unsupported) during restore;
    /// fall back quietly to the agent terminal and clear the remembered shell.
    case fellBackToAgent
    /// A shell that was already resolved on screen disappeared; keep it unavailable with keys
    /// disabled until the user explicitly switches back to Agent.
    case unavailable(String)
}

/// Bounded, in-memory store for each agent's right-hand tools panel state during one app run.
///
/// Rules:
/// - Keyed by `(machine, paneID)` so identical pane IDs on two machines never collide.
/// - Only explicit user opens/switches/closes update `openTab`; non-user transitions (leaving the
///   page, switching Chat/Terminal/Topics, narrow layout, page disposal) never clear it.
/// - On narrow/phone-width screens where the panel would cover the chat, restore opens nothing
///   visibly, while still restoring `selectedTerminalPaneID` and `lastTab` for when opened.
/// - Preview restores only when the pane already has loaded preview content (no unrequested reads).
/// - A remembered terminal is never dropped while `pane.list` is pending or failing; once
///   authoritatively loaded without that shell (or unsupported), it falls back quietly to Agent
///   while keeping `openTab` intact.
/// - Entries for gone agents on a machine can be pruned, and total capacity stays bounded (LRU).
public struct ChatToolsMemoryStore: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var openTab: ChatTool?
        public var selectedTerminalPaneID: String?

        public init(openTab: ChatTool? = nil, selectedTerminalPaneID: String? = nil) {
            self.openTab = openTab
            self.selectedTerminalPaneID = selectedTerminalPaneID
        }

        public var isEmpty: Bool {
            openTab == nil && selectedTerminalPaneID == nil
        }
    }

    public struct RestorePlan: Equatable, Sendable {
        /// The tab to open visibly (`nil` if closed, narrow/covering layout, or empty Preview).
        public let visibleTab: ChatTool?
        /// The remembered tab to seed `lastSelection` so a manual toggle opens the same tab.
        public let lastTab: ChatTool?
        /// The remembered side-panel terminal (`nil` = Agent terminal), restored even on narrow widths.
        public let selectedTerminalPaneID: String?

        public init(visibleTab: ChatTool?, lastTab: ChatTool?, selectedTerminalPaneID: String?) {
            self.visibleTab = visibleTab
            self.lastTab = lastTab
            self.selectedTerminalPaneID = selectedTerminalPaneID
        }
    }

    public let maxEntries: Int
    private var entries: [ChatToolsAgentKey: Entry] = [:]
    /// LRU order: oldest at index 0, most-recently-used at the end.
    private var order: [ChatToolsAgentKey] = []

    public init(maxEntries: Int = 64) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { entries.count }

    public func entry(for key: ChatToolsAgentKey) -> Entry? {
        entries[key]
    }

    /// Records an explicit user open/tab-switch or explicit user close (X / toggle).
    /// Non-user transitions must not call this with `nil`.
    public mutating func setUserTab(_ tab: ChatTool?, for key: ChatToolsAgentKey) {
        var entry = entries[key] ?? Entry()
        entry.openTab = tab
        store(entry, for: key)
    }

    /// Records the user's selected side-panel terminal (`nil` = Agent terminal).
    public mutating func setSelectedTerminal(_ paneID: String?, for key: ChatToolsAgentKey) {
        var entry = entries[key] ?? Entry()
        entry.selectedTerminalPaneID = paneID
        store(entry, for: key)
    }

    /// Computes what to restore when entering or returning to an agent's Chat view.
    public mutating func restore(
        for key: ChatToolsAgentKey,
        canDockSideBySide: Bool,
        hasPreviewContent: Bool
    ) -> RestorePlan {
        guard let entry = entries[key] else {
            return RestorePlan(visibleTab: nil, lastTab: nil, selectedTerminalPaneID: nil)
        }
        touch(key)
        let visibleTab: ChatTool?
        if !canDockSideBySide {
            visibleTab = nil
        } else if entry.openTab == .preview && !hasPreviewContent {
            visibleTab = nil
        } else {
            visibleTab = entry.openTab
        }
        return RestorePlan(
            visibleTab: visibleTab,
            lastTab: entry.openTab,
            selectedTerminalPaneID: entry.selectedTerminalPaneID
        )
    }

    /// Resolves a remembered side-panel terminal against the current `pane.list` state.
    ///
    /// Automatic fallback to the agent applies only while restoring (`allowFallbackToAgent == true`).
    /// Once a shell has been resolved on screen (`allowFallbackToAgent == false`), its disappearance
    /// stays `.unavailable` so a key tap can never silently retarget the conversation's agent.
    public mutating func resolveTerminal(
        for key: ChatToolsAgentKey,
        listState: SideTerminalListState,
        allowFallbackToAgent: Bool = true
    ) -> SideTerminalResolution {
        guard let remembered = entries[key]?.selectedTerminalPaneID else {
            return .agent
        }
        switch listState {
        case .pending:
            return .awaitingList(remembered)
        case .failed(let known):
            if known.contains(remembered) {
                return .shell(remembered)
            }
            return .awaitingList(remembered)
        case .loaded(let live):
            if live.contains(remembered) {
                return .shell(remembered)
            }
            guard allowFallbackToAgent else { return .unavailable(remembered) }
            setSelectedTerminal(nil, for: key)
            return .fellBackToAgent
        case .unsupported:
            guard allowFallbackToAgent else { return .unavailable(remembered) }
            setSelectedTerminal(nil, for: key)
            return .fellBackToAgent
        }
    }

    /// Removes entries for one machine whose agents are no longer in `livePaneIDs`,
    /// optionally protecting the currently fronted pane. Entries on other machines stay intact.
    public mutating func prune(
        machine: String,
        livePaneIDs: Set<String>,
        keeping protectedPaneID: String? = nil
    ) {
        let stale = entries.keys.filter { key in
            key.machine == machine
                && key.paneID != protectedPaneID
                && !livePaneIDs.contains(key.paneID)
        }
        for key in stale {
            remove(key)
        }
    }

    /// Removes one agent's entry (e.g. a revoked or removed guest share).
    public mutating func remove(_ key: ChatToolsAgentKey) {
        entries.removeValue(forKey: key)
        order.removeAll { $0 == key }
    }

    private mutating func store(_ entry: Entry, for key: ChatToolsAgentKey) {
        if entry.isEmpty {
            remove(key)
            return
        }
        entries[key] = entry
        touch(key)
        while entries.count > maxEntries, let oldest = order.first {
            order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    private mutating func touch(_ key: ChatToolsAgentKey) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }
}
