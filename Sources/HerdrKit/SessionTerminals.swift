import Foundation

/// One pane returned by herdr `pane.list`.
public struct PaneInfo: Equatable, Hashable, Sendable, Decodable {
    public let paneID: String
    public let terminalID: String?
    public let workspaceID: String?
    public let tabID: String?
    public let cwd: String?
    public let foregroundCwd: String?
    public let label: String?
    public let agent: String?
    /// True when `agent_session` is present and non-empty (non-empty string or non-empty object).
    public let hasAgentSession: Bool

    public init(
        paneID: String,
        terminalID: String? = nil,
        workspaceID: String? = nil,
        tabID: String? = nil,
        cwd: String? = nil,
        foregroundCwd: String? = nil,
        label: String? = nil,
        agent: String? = nil,
        hasAgentSession: Bool = false
    ) {
        self.paneID = paneID
        self.terminalID = terminalID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.cwd = cwd
        self.foregroundCwd = foregroundCwd
        self.label = label
        self.agent = agent
        self.hasAgentSession = hasAgentSession
    }

    enum CodingKeys: String, CodingKey {
        case paneID = "pane_id"
        case terminalID = "terminal_id"
        case workspaceID = "workspace_id"
        case tabID = "tab_id"
        case cwd
        case foregroundCwd = "foreground_cwd"
        case label
        case agent
        case agentSession = "agent_session"
    }

    private struct IgnoredJSONValue: Decodable {}

    private struct AgentSessionPresence: Decodable {
        let isPresent: Bool

        init(from decoder: Decoder) throws {
            let single = try decoder.singleValueContainer()
            if single.decodeNil() {
                isPresent = false
                return
            }
            if let str = try? single.decode(String.self) {
                isPresent = !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return
            }
            if let dict = try? single.decode([String: IgnoredJSONValue].self) {
                isPresent = !dict.isEmpty
                return
            }
            isPresent = true
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paneID = try c.decode(String.self, forKey: .paneID)
        terminalID = try c.decodeIfPresent(String.self, forKey: .terminalID)
        workspaceID = try c.decodeIfPresent(String.self, forKey: .workspaceID)
        tabID = try c.decodeIfPresent(String.self, forKey: .tabID)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        foregroundCwd = try c.decodeIfPresent(String.self, forKey: .foregroundCwd)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        agent = try c.decodeIfPresent(String.self, forKey: .agent)
        if let presence = try c.decodeIfPresent(AgentSessionPresence.self, forKey: .agentSession) {
            hasAgentSession = presence.isPresent
        } else {
            hasAgentSession = false
        }
    }

    /// Trimmed server label, or nil when absent/blank.
    public var trimmedLabel: String? {
        guard let label else { return nil }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A plain shell terminal is a pane with no `agent` and no `agent_session`.
    public var isPlainShell: Bool {
        let agentEmpty = agent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        return agentEmpty && !hasAgentSession
    }
}

/// One plain-shell terminal derived from herdr's `pane.list`.
public struct SessionTerminal: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { paneID }
    public let paneID: String
    public let terminalID: String?
    public let workspaceID: String?
    public let tabID: String?
    public let cwd: String?
    public let foregroundCwd: String?
    /// Display name: the server `label` when non-empty, else "Terminal".
    public let label: String
    /// True when the server carries a non-empty `label` for this pane.
    public let hasServerLabel: Bool

    /// The terminal's live directory when reported (`foreground_cwd` preferred over `cwd`).
    public var effectiveCwd: String? {
        if let fg = foregroundCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !fg.isEmpty {
            return fg
        }
        if let dir = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            return dir
        }
        return nil
    }

    public init(pane: PaneInfo) {
        self.paneID = pane.paneID
        self.terminalID = pane.terminalID
        self.workspaceID = pane.workspaceID
        self.tabID = pane.tabID
        self.cwd = pane.cwd
        self.foregroundCwd = pane.foregroundCwd
        if let trimmed = pane.trimmedLabel {
            self.label = trimmed
            self.hasServerLabel = true
        } else {
            self.label = SessionTerminals.fallbackLabel
            self.hasServerLabel = false
        }
    }
}

/// Pure rules for server-backed plain-shell terminals: filtering, display-name fallback,
/// next-free "Terminal N" numbering, and one-shot migration from the retired local stores.
public enum SessionTerminals {
    public static let fallbackLabel = "Terminal"
    public static let legacyV2DefaultsKey = "dev.herdr.savedTerminals.v2"
    public static let legacyV1DefaultsKey = "dev.herdr.savedTerminals.v1"

    /// Plain-shell terminals from `pane.list`, preserving exact server order.
    public static func list(from panes: [PaneInfo]) -> [SessionTerminal] {
        panes.filter(\.isPlainShell).map(SessionTerminal.init(pane:))
    }

    /// Lowest free "Terminal N" (N >= 1) not used by any current pane label in the session.
    public static func nextDefaultLabel(existingLabels: [String?]) -> String {
        let prefix = "\(fallbackLabel) "
        var used = Set<Int>()
        for raw in existingLabels {
            guard let raw else { continue }
            let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard label.hasPrefix(prefix) else { continue }
            let suffix = String(label.dropFirst(prefix.count))
            if let n = Int(suffix), n > 0, String(n) == suffix {
                used.insert(n)
            }
        }
        var n = 1
        while used.contains(n) { n += 1 }
        return "\(prefix)\(n)"
    }

    /// Lowest free "Terminal N" across all panes in `pane.list`.
    public static func nextDefaultLabel(in panes: [PaneInfo]) -> String {
        nextDefaultLabel(existingLabels: panes.map(\.label))
    }

    // MARK: one-shot legacy migration

    public struct LegacyTerminalRename: Equatable, Sendable {
        public let paneID: String
        public let label: String
    }

    public struct LegacyMigrationPlan: Equatable, Sendable {
        public let renames: [LegacyTerminalRename]
        /// Encoded JSON to write back to `legacyV2DefaultsKey` when other hosts still have
        /// unmigrated buckets; nil when `legacyV2DefaultsKey` should be removed or was absent.
        public let updatedV2Data: Data?
        /// True when `legacyV2DefaultsKey` existed and should be removed.
        public let deleteV2Key: Bool
        /// True when `legacyV1DefaultsKey` existed and should be removed.
        public let deleteV1Key: Bool
    }

    private struct LegacySavedTerminal: Codable {
        let paneID: String
        let label: String
    }

    private struct LegacySavedTerminals: Codable {
        let terminals: [LegacySavedTerminal]
    }

    private struct LegacyHostScopedTerminals: Codable {
        var byHost: [String: LegacySavedTerminals]
    }

    /// Computes the one-shot migration for `hostKey` from the retired UserDefaults blobs.
    ///
    /// For each saved terminal in this scope whose pane still exists in `livePanes` as a
    /// plain shell (`isPlainShell`) with an empty server label, emits a `pane.rename` to the
    /// saved local label. Always drops this scope's local store entry (and removes the
    /// UserDefaults key once empty or corrupt) so migration never loops.
    public static func planLegacyMigration(
        v2Data: Data?,
        v1Data: Data?,
        hostKey: String,
        isDefaultSession: Bool,
        livePanes: [PaneInfo]
    ) -> LegacyMigrationPlan {
        guard v2Data != nil || v1Data != nil else {
            return LegacyMigrationPlan(renames: [], updatedV2Data: nil, deleteV2Key: false, deleteV1Key: false)
        }

        let liveByID = Dictionary(livePanes.map { ($0.paneID, $0) }, uniquingKeysWith: { first, _ in first })

        func collectRenames(from saved: [LegacySavedTerminal]) -> [LegacyTerminalRename] {
            var seen = Set<String>()
            var result: [LegacyTerminalRename] = []
            for item in saved {
                guard !seen.contains(item.paneID) else { continue }
                let trimmed = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                guard let live = liveByID[item.paneID], live.isPlainShell, live.trimmedLabel == nil else { continue }
                seen.insert(item.paneID)
                result.append(LegacyTerminalRename(paneID: item.paneID, label: trimmed))
            }
            return result
        }

        if let v2Data {
            if var book = try? JSONDecoder().decode(LegacyHostScopedTerminals.self, from: v2Data) {
                let saved = book.byHost.removeValue(forKey: hostKey)?.terminals ?? []
                let renames = collectRenames(from: saved)
                if book.byHost.isEmpty {
                    return LegacyMigrationPlan(
                        renames: renames,
                        updatedV2Data: nil,
                        deleteV2Key: true,
                        deleteV1Key: v1Data != nil
                    )
                }
                let updated = try? JSONEncoder().encode(book)
                return LegacyMigrationPlan(
                    renames: renames,
                    updatedV2Data: updated,
                    deleteV2Key: updated == nil,
                    deleteV1Key: v1Data != nil
                )
            }
            // Corrupt v2 payload: drop it (and fall through to v1 if default session).
            if let v1Data, isDefaultSession,
               let legacy = try? JSONDecoder().decode(LegacySavedTerminals.self, from: v1Data) {
                return LegacyMigrationPlan(
                    renames: collectRenames(from: legacy.terminals),
                    updatedV2Data: nil,
                    deleteV2Key: true,
                    deleteV1Key: true
                )
            }
            return LegacyMigrationPlan(
                renames: [],
                updatedV2Data: nil,
                deleteV2Key: true,
                deleteV1Key: v1Data != nil && isDefaultSession
            )
        }

        // Only v1 exists. Legacy v1 predates named sessions, so migrate on the default session.
        guard let v1Data, isDefaultSession else {
            return LegacyMigrationPlan(renames: [], updatedV2Data: nil, deleteV2Key: false, deleteV1Key: false)
        }
        if let legacy = try? JSONDecoder().decode(LegacySavedTerminals.self, from: v1Data) {
            return LegacyMigrationPlan(
                renames: collectRenames(from: legacy.terminals),
                updatedV2Data: nil,
                deleteV2Key: false,
                deleteV1Key: true
            )
        }
        return LegacyMigrationPlan(renames: [], updatedV2Data: nil, deleteV2Key: false, deleteV1Key: true)
    }
}
