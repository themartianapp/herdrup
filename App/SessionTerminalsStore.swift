import Foundation
import HerdrKit
import Observation
import os

/// Server-backed list of plain-shell terminals for one connected `TerminalHomeView`.
///
/// Reads herdr `pane.list` (no workspace filter) whenever the home refreshes its agent list
/// or after a terminal create/rename/close. Runs a one-shot migration from the retired
/// UserDefaults stores (`dev.herdr.savedTerminals.v2` / `.v1`) on the first `pane.list`
/// response for a scope, renaming only live panes whose server label is empty and dropping
/// the local store immediately without retrying.
@MainActor @Observable
final class SessionTerminalsStore {
    private static let log = Logger(subsystem: "herdrup", category: "session-terminals")

    /// Plain-shell terminals from the latest `pane.list`, in server order.
    private(set) var terminals: [SessionTerminal] = []
    /// Lightweight scoping identity for live agents on this connection, used to include
    /// folder-peer terminals in the chat toolbar without extra network requests. Observed, so
    /// an open toolbar follows a roster that arrives after `pane.list`; no list row reads it.
    private(set) var agentOwners: [SideTerminalOwnerByName] = []
    /// Authoritative availability of `pane.list` (pending, failed with last-known IDs, loaded, or unsupported).
    private(set) var listState: SideTerminalListState = .pending

    /// Updates the cached agent scoping identities from the latest roster snapshot.
    func updateAgentOwners(_ agents: [AgentInfo]) {
        let updated = agents.compactMap(SideTerminalOwnerByName.init(agent:))
        if updated != agentOwners {
            agentOwners = updated
        }
    }
    /// False when the server does not implement `pane.list` or forbids it (e.g. older
    /// daemon or guest); the UI hides only the terminal list.
    var supported: Bool { listState != .unsupported }

    /// Authoritative list state for a pane's side-terminal toolbar, including `.pending`
    /// while the agent has not loaded yet and `.unsupported` when sharing is unavailable.
    func listState(for agent: AgentInfo?, paneID: String, client: HerdrClient) -> SideTerminalListState {
        guard !client.actsAsGuest, supported, !paneID.contains("/") else { return .unsupported }
        guard let agent else { return .pending }
        guard agent.paneID == paneID, agent.machineID == nil,
              agent.guestRunning == nil, agent.archived == nil else {
            return .unsupported
        }
        return listState
    }

    /// Whether this pane can create and list shared plain-shell terminals on its machine.
    func canShare(for agent: AgentInfo?, paneID: String, client: HerdrClient) -> Bool {
        agent != nil && listState(for: agent, paneID: paneID, client: client) != .unsupported
    }

    @ObservationIgnored private var hostKey = ""
    @ObservationIgnored private var isDefaultSession = true
    @ObservationIgnored private var migratedScopeKeys: Set<String> = []
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var isMockMode: Bool {
        #if DEBUG
        return ScreenshotMock.mode != nil
        #else
        return false
        #endif
    }

    /// Binds the store to the current host/session scope for one-shot legacy migration.
    func attach(hostKey: String, isDefaultSession: Bool) {
        if !self.hostKey.isEmpty, self.hostKey != hostKey {
            if !terminals.isEmpty { terminals = [] }
            if listState != .pending { listState = .pending }
        }
        self.hostKey = hostKey
        self.isDefaultSession = isDefaultSession
    }

    /// Re-reads `pane.list` from the server. Coalesced so concurrent refreshes share one
    /// follow-up read instead of racing.
    func refresh(client: HerdrClient) async {
        if client.actsAsGuest {
            if !terminals.isEmpty { terminals = [] }
            if listState != .unsupported { listState = .unsupported }
            return
        }
        guard supported else { return }
        if fetching {
            refreshQueued = true
            return
        }
        fetching = true
        defer { fetching = false }

        repeat {
            refreshQueued = false
            do {
                let panes = try await client.listPanes()
                // The agent list's rows read `terminals`: an equal write would redraw them all.
                let listed = SessionTerminals.list(from: panes)
                if listed != terminals { terminals = listed }
                let loadedState = SideTerminalListState.loaded(Set(listed.map(\.paneID)))
                if listState != loadedState { listState = loadedState }

                if !isMockMode, !hostKey.isEmpty, !migratedScopeKeys.contains(hostKey) {
                    migratedScopeKeys.insert(hostKey)
                    let renamedAny = await migrateLegacyIfNeeded(
                        client: client,
                        hostKey: hostKey,
                        isDefaultSession: isDefaultSession,
                        livePanes: panes
                    )
                    if renamedAny, let updated = try? await client.listPanes() {
                        terminals = SessionTerminals.list(from: updated)
                        listState = .loaded(Set(terminals.map(\.paneID)))
                    }
                }
            } catch let api as APIError where HerdrClient.isUnknownMethod(api, "pane.list")
                || api.code == "guest_forbidden"
                || api.code == "forbidden" {
                if !terminals.isEmpty { terminals = [] }
                if listState != .unsupported { listState = .unsupported }
                refreshQueued = false
                return
            } catch {
                // Transient transport error: keep the last known list and retry on the next refresh.
                let failedState = SideTerminalListState.failed(known: Set(terminals.map(\.paneID)))
                if listState != failedState { listState = failedState }
                break
            }
        } while refreshQueued && supported && !Task.isCancelled
    }

    /// Creates a new plain-shell terminal via `pane.split`, assigns the lowest free
    /// "Terminal N" via `pane.rename` (best-effort; keeps the pane as "Terminal" if rename
    /// fails), and updates `terminals` from the single pre-rename `pane.list` read.
    func createTerminal(
        client: HerdrClient,
        cwd: String?,
        focus: Bool = true
    ) async throws -> SessionTerminal {
        let paneID = try await client.splitPane(cwd: cwd, focus: focus)
        let preRenamePanes = try? await client.listPanes()
        let defaultLabel = SessionTerminals.nextDefaultLabel(
            existingLabels: preRenamePanes?.map(\.label) ?? terminals.map { $0.label as String? }
        )
        var assignedLabel: String?
        do {
            try await client.renamePane(paneID: paneID, label: defaultLabel)
            assignedLabel = defaultLabel
        } catch {
            Self.log.warning(
                "Default rename failed for new terminal \(paneID, privacy: .public): \(String(describing: error), privacy: .public)"
            )
        }
        if var updated = preRenamePanes {
            if let idx = updated.firstIndex(where: { $0.paneID == paneID }) {
                let existing = updated[idx]
                updated[idx] = PaneInfo(
                    paneID: existing.paneID,
                    terminalID: existing.terminalID,
                    workspaceID: existing.workspaceID,
                    tabID: existing.tabID,
                    cwd: existing.cwd ?? cwd,
                    foregroundCwd: existing.foregroundCwd,
                    label: assignedLabel ?? existing.label,
                    agent: existing.agent,
                    hasAgentSession: existing.hasAgentSession
                )
            } else {
                updated.append(PaneInfo(paneID: paneID, cwd: cwd, label: assignedLabel))
            }
            terminals = SessionTerminals.list(from: updated)
            let loadedState = SideTerminalListState.loaded(Set(terminals.map(\.paneID)))
            if listState != loadedState { listState = loadedState }
        } else {
            await refresh(client: client)
        }
        if let live = terminals.first(where: { $0.paneID == paneID }) {
            return live
        }
        return SessionTerminal(pane: PaneInfo(paneID: paneID, cwd: cwd, label: assignedLabel))
    }

    /// Renames a terminal via `pane.rename` and refreshes `pane.list`.
    func renameTerminal(paneID: String, to label: String, client: HerdrClient) async throws {
        try await client.renamePane(paneID: paneID, label: label)
        await refresh(client: client)
    }

    /// Closes a terminal via `pane.close` and refreshes `pane.list`.
    func closeTerminal(paneID: String, client: HerdrClient) async throws {
        try await client.closePane(paneID: paneID)
        await refresh(client: client)
    }

    /// One-shot migration from the retired UserDefaults stores. Logs any rename failure
    /// and always drops this scope's local store so migration never retries.
    private func migrateLegacyIfNeeded(
        client: HerdrClient,
        hostKey: String,
        isDefaultSession: Bool,
        livePanes: [PaneInfo]
    ) async -> Bool {
        let v2Data = defaults.data(forKey: SessionTerminals.legacyV2DefaultsKey)
        let v1Data = defaults.data(forKey: SessionTerminals.legacyV1DefaultsKey)
        let plan = SessionTerminals.planLegacyMigration(
            v2Data: v2Data,
            v1Data: v1Data,
            hostKey: hostKey,
            isDefaultSession: isDefaultSession,
            livePanes: livePanes
        )
        defer {
            if plan.deleteV2Key {
                defaults.removeObject(forKey: SessionTerminals.legacyV2DefaultsKey)
            } else if let updatedV2 = plan.updatedV2Data {
                defaults.set(updatedV2, forKey: SessionTerminals.legacyV2DefaultsKey)
            }
            if plan.deleteV1Key {
                defaults.removeObject(forKey: SessionTerminals.legacyV1DefaultsKey)
            }
        }
        var renamedAny = false
        for item in plan.renames {
            do {
                try await client.renamePane(paneID: item.paneID, label: item.label)
                renamedAny = true
            } catch {
                Self.log.warning(
                    "Legacy terminal label migration failed for \(item.paneID, privacy: .public): \(String(describing: error), privacy: .public)"
                )
            }
        }
        return renamedAny
    }
}
