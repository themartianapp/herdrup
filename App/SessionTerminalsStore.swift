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
    /// All panes from the latest `pane.list`, used as fallback when choosing the next
    /// free "Terminal N" label if an immediate pre-rename `pane.list` fails.
    private(set) var allPanes: [PaneInfo] = []
    /// False when the server does not implement `pane.list` or forbids it (e.g. older
    /// daemon or guest); the UI hides only the terminal list.
    private(set) var supported = true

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
        self.hostKey = hostKey
        self.isDefaultSession = isDefaultSession
    }

    /// Re-reads `pane.list` from the server. Coalesced so concurrent refreshes share one
    /// follow-up read instead of racing.
    func refresh(client: HerdrClient) async {
        if client.actsAsGuest {
            allPanes = []
            terminals = []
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
                allPanes = panes
                terminals = SessionTerminals.list(from: panes)

                if !isMockMode, !hostKey.isEmpty, !migratedScopeKeys.contains(hostKey) {
                    migratedScopeKeys.insert(hostKey)
                    let renamedAny = await migrateLegacyIfNeeded(
                        client: client,
                        hostKey: hostKey,
                        isDefaultSession: isDefaultSession,
                        livePanes: panes
                    )
                    if renamedAny, let updated = try? await client.listPanes() {
                        allPanes = updated
                        terminals = SessionTerminals.list(from: updated)
                    }
                }
            } catch let api as APIError where HerdrClient.isUnknownMethod(api, "pane.list")
                || api.code == "guest_forbidden"
                || api.code == "forbidden" {
                supported = false
                allPanes = []
                terminals = []
                refreshQueued = false
                return
            } catch {
                // Transient transport error: keep the last known list and retry on the next refresh.
                break
            }
        } while refreshQueued && supported && !Task.isCancelled
    }

    /// Creates a new plain-shell terminal via `pane.split`, assigns the lowest free
    /// "Terminal N" via `pane.rename` (best-effort; keeps the pane as "Terminal" if rename
    /// fails), and refreshes `pane.list`.
    func createTerminal(
        client: HerdrClient,
        cwd: String?,
        focus: Bool = true
    ) async throws -> SessionTerminal {
        let paneID = try await client.splitPane(cwd: cwd, focus: focus)
        let currentPanes = (try? await client.listPanes()) ?? allPanes
        let defaultLabel = SessionTerminals.nextDefaultLabel(in: currentPanes)
        var assignedLabel: String?
        do {
            try await client.renamePane(paneID: paneID, label: defaultLabel)
            assignedLabel = defaultLabel
        } catch {
            Self.log.warning(
                "Default rename failed for new terminal \(paneID, privacy: .public): \(String(describing: error), privacy: .public)"
            )
        }
        await refresh(client: client)
        if let live = terminals.first(where: { $0.paneID == paneID }) {
            return live
        }
        return SessionTerminal(pane: PaneInfo(paneID: paneID, label: assignedLabel))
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
