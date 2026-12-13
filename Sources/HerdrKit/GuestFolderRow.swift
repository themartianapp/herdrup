import Foundation

// A guest's dynamic folder share drawn as the owner's folder row (`AgentFolderRow`): the
// host's live members as list rows and the folder summary built from them.

extension AgentFolderSummary {
    /// The live members of a folder share's `agent.list`, most urgent first like the owner's
    /// list. A member the host reports as not running (`guest_running: false`, the agent is
    /// no longer the pane's foreground program) is stopped, as the owner's list shows it,
    /// so the folder row counts it in its stopped pill.
    public static func guestFolderRows(_ agents: [AgentInfo]) -> [AgentRow] {
        let running = Set(agents.lazy.filter { $0.guestRunning != false }.map(\.paneID))
        return AgentList(agents: agents, livePaneIDs: running).rows
    }

    /// A folder share as the owner's folder row draws it: the folder `id` under the title the
    /// guest shows (`name`), its live `members` (from `guestFolderRows`) and whether it is
    /// open on this device.
    public static func guestFolderShare(id: String, name: String, members: [AgentRow],
                                        isOpen: Bool) -> AgentFolderSummary {
        AgentFolderSummary(
            folder: AgentFolder(id: id, name: name, order: 0, members: members.compactMap(\.info.name)),
            members: members, isOpen: isOpen)
    }
}
