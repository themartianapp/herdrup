import Foundation

/// One agent (the current agent or a peer in the same HerdrUp agent folder) whose
/// machine and working directory define which plain-shell terminals belong to it.
public struct SideTerminalOwner: Equatable, Hashable, Sendable {
    public let machineID: String?
    public let cwd: String?

    public init(machineID: String? = nil, cwd: String? = nil) {
        self.machineID = Self.nonEmpty(machineID)
        self.cwd = Self.nonEmpty(cwd)
    }

    public init(agent: AgentInfo) {
        self.init(machineID: agent.machineID, cwd: agent.cwd)
    }

    fileprivate static func nonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Output of scoping a machine's plain-shell terminal list for the chat terminal toolbar.
public struct SideTerminalScopeResult: Equatable, Sendable {
    /// Terminals to display in the main part of the picker, preserving exact server order.
    public let visible: [SessionTerminal]
    /// Terminals excluded from `visible` (shown in the "Show all (N)" submenu), preserving
    /// exact server order.
    public let hidden: [SessionTerminal]
    /// True when the server provided directory metadata and scoping was evaluated.
    public let scopingActive: Bool

    public init(
        visible: [SessionTerminal],
        hidden: [SessionTerminal] = [],
        scopingActive: Bool = true
    ) {
        self.visible = visible
        self.hidden = hidden
        self.scopingActive = scopingActive
    }

    /// True when the filter hides at least one terminal (so the "Show all (N)" submenu applies).
    public var hasHidden: Bool { scopingActive && !hidden.isEmpty }
}

/// Pure scoping rules for the chat right-toolbar terminal list (shared rule with desktop/web).
///
/// Live herdr sessions place almost every local agent into one shared workspace
/// (`w6536a4e5b44342`), so `workspace_id` is NOT used for scoping. Instead:
/// - Same machine is required when both sides carry a machine ID.
/// - A terminal belongs if **either** its `cwd` **or** its `foregroundCwd` equals or lies
///   beneath any non-broad owner directory (current agent + live peers in the same HerdrUp
///   agent folder), compared on whole path components after normalizing slashes.
/// - Broad agent directories (empty/unknown, `"/"`, `"~"`, `"/root"`, `"/home/<user>"`,
///   `"/Users/<user>"`, or explicit `homeDir`) never match.
/// - Older servers that omit `cwd` and `foreground_cwd` on every terminal leave
///   `scopingActive == false` (all terminals in `visible`, `hidden` empty, no submenu).
/// - Pinned terminals (currently selected/remembered or newly created) always stay in
///   `visible` in original order and are excluded from `hidden`.
public enum SideTerminalScope {
    /// Normalizes a path: trims whitespace, replaces `\` with `/`, collapses repeated `/`,
    /// and strips trailing slashes except for `"/"`. Returns nil for empty/blank input.
    public static func normalizePath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var collapsed = ""
        collapsed.reserveCapacity(trimmed.count)
        var prevSlash = false
        for rawCh in trimmed {
            let ch: Character = rawCh == "\\" ? "/" : rawCh
            if ch == "/" {
                if !prevSlash {
                    collapsed.append(ch)
                    prevSlash = true
                }
            } else {
                collapsed.append(ch)
                prevSlash = false
            }
        }
        while collapsed.count > 1, collapsed.hasSuffix("/") {
            collapsed.removeLast()
        }
        return collapsed.isEmpty ? nil : collapsed
    }

    /// True for directories that would match almost everything on a machine:
    /// `"/"`, `"~"`, `"/root"`, `"/home/<user>"`, `"/Users/<user>"`, or explicit `homeDir`.
    public static func isBroadDirectory(_ normalizedPath: String, homeDir: String? = nil) -> Bool {
        if normalizedPath == "/" || normalizedPath == "~" || normalizedPath == "/root" {
            return true
        }
        if let normHome = normalizePath(homeDir), normalizedPath == normHome {
            return true
        }
        let parts = normalizedPath.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count == 2, parts[0] == "home" || parts[0] == "Users" {
            return true
        }
        return false
    }

    /// Whole-component containment: true when `candidate` equals `root` or lies strictly
    /// beneath `root` (`"/a/b"` contains `"/a/b"` and `"/a/b/c"`, not `"/a/bc"`).
    public static func path(_ candidate: String, isWithin root: String) -> Bool {
        guard let normCandidate = normalizePath(candidate),
              let normRoot = normalizePath(root) else {
            return false
        }
        if normCandidate == normRoot { return true }
        if normRoot == "/" { return normCandidate.hasPrefix("/") }
        return normCandidate.hasPrefix(normRoot + "/")
    }

    /// Builds the owner list for `agent`, including live same-machine peer agents in the
    /// same HerdrUp agent folder when `folderDocument` is available.
    public static func owners(
        for agent: AgentInfo?,
        folderDocument: AgentGroupsDocument?,
        peers: [SideTerminalOwnerByName]
    ) -> [SideTerminalOwner] {
        guard let agent else { return [] }
        let selfOwner = SideTerminalOwner(agent: agent)
        var result = [selfOwner]
        guard selfOwner.machineID == nil,
              let name = agent.name,
              let folder = folderDocument?.folder(containing: name) else {
            return result
        }
        let memberSet = Set(folder.members)
        for peer in peers where peer.paneID != agent.paneID
            && peer.owner.machineID == nil
            && memberSet.contains(peer.name) {
            result.append(peer.owner)
        }
        return result
    }

    /// Reports whether a `pane.split` failure message indicates the requested `cwd` no longer exists.
    public static func isMissingDirectoryMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("no such file or directory")
            || lower.contains("does not exist")
            || lower.contains("not a directory")
            || lower.contains("cannot find the path specified")
            || lower.contains("directory name is invalid") {
            return true
        }
        let tokens = lower.split { !($0.isLetter || $0.isNumber) }
        return tokens.contains("enoent") || tokens.contains("enotdir")
    }

    /// Reports whether an error from `pane.split` indicates the requested `cwd` no longer exists.
    public static func isMissingDirectoryError(_ error: Error) -> Bool {
        if let api = error as? APIError {
            return isMissingDirectoryMessage(api.message)
        }
        return isMissingDirectoryMessage(error.localizedDescription)
    }

    /// Returns whether `terminal` belongs to any owner in `owners` by matching either
    /// `terminal.cwd` or `terminal.foregroundCwd`.
    public static func belongs(
        _ terminal: SessionTerminal,
        terminalMachineID: String? = nil,
        to owners: [SideTerminalOwner],
        homeDir: String? = nil
    ) -> Bool {
        let termMachine = SideTerminalOwner.nonEmpty(terminalMachineID)
        let termDirs = [normalizePath(terminal.cwd), normalizePath(terminal.foregroundCwd)].compactMap { $0 }
        guard !termDirs.isEmpty else { return false }

        for owner in owners {
            if let ownerMachine = owner.machineID, let termMachine, ownerMachine != termMachine {
                continue
            }
            guard let ownerDir = normalizePath(owner.cwd),
                  !isBroadDirectory(ownerDir, homeDir: homeDir) else {
                continue
            }
            if termDirs.contains(where: { path($0, isWithin: ownerDir) }) {
                return true
            }
        }
        return false
    }

    /// Partitions `terminals` into `visible` (belonging or pinned) and `hidden` (for the
    /// "Show all (N)" submenu), preserving exact server order in both lists.
    public static func filter(
        _ terminals: [SessionTerminal],
        owners: [SideTerminalOwner],
        selectedPaneID: String?,
        pinnedPaneIDs: Set<String> = [],
        homeDir: String? = nil,
        terminalMachineID: ((SessionTerminal) -> String?)? = nil
    ) -> SideTerminalScopeResult {
        guard !terminals.isEmpty, !owners.isEmpty else {
            return SideTerminalScopeResult(
                visible: terminals,
                hidden: [],
                scopingActive: false
            )
        }

        let serverHasCwd = terminals.contains {
            normalizePath($0.cwd) != nil || normalizePath($0.foregroundCwd) != nil
        }
        if !serverHasCwd {
            return SideTerminalScopeResult(
                visible: terminals,
                hidden: [],
                scopingActive: false
            )
        }

        var pinned = pinnedPaneIDs
        if let selectedPaneID { pinned.insert(selectedPaneID) }

        var visible: [SessionTerminal] = []
        var hidden: [SessionTerminal] = []
        visible.reserveCapacity(terminals.count)
        for terminal in terminals {
            let doesBelong = belongs(
                terminal,
                terminalMachineID: terminalMachineID?(terminal),
                to: owners,
                homeDir: homeDir
            )
            if doesBelong || pinned.contains(terminal.paneID) {
                visible.append(terminal)
            } else {
                hidden.append(terminal)
            }
        }

        return SideTerminalScopeResult(
            visible: visible,
            hidden: hidden,
            scopingActive: true
        )
    }
}

/// Lightweight snapshot of a live agent's scoping identity, used to look up folder peers
/// without retaining full `AgentInfo` payloads or triggering UI invalidations.
public struct SideTerminalOwnerByName: Equatable, Hashable, Sendable {
    public let name: String
    public let paneID: String
    public let owner: SideTerminalOwner

    public init(name: String, paneID: String, owner: SideTerminalOwner) {
        self.name = name
        self.paneID = paneID
        self.owner = owner
    }

    public init?(agent: AgentInfo) {
        guard let name = agent.name, !name.isEmpty else { return nil }
        self.name = name
        self.paneID = agent.paneID
        self.owner = SideTerminalOwner(agent: agent)
    }
}
