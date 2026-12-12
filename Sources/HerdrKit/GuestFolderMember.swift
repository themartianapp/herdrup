import Foundation

/// One live agent of a shared folder as a guest addresses it: the terminal it sends to
/// (`terminal_id`, else the pane on an older host) and the name it posts Grams to (the
/// agent's name, else what the listing shows for it).
public struct GuestFolderMember: Equatable, Hashable, Sendable {
    public let target: String
    public let name: String

    public init(target: String, name: String) {
        self.target = target
        self.name = name
    }

    public init(agent: AgentInfo) {
        if let terminalID = agent.terminalID, !terminalID.isEmpty {
            target = terminalID
        } else {
            target = agent.paneID
        }
        if let name = agent.name, !name.isEmpty {
            self.name = name
        } else {
            name = agent.displayName
        }
    }

    /// The same member under a new host name (the owner renamed the agent).
    public func renamed(_ name: String) -> GuestFolderMember {
        GuestFolderMember(target: target, name: name)
    }
}

/// Which folder member a guest pane's composer content belongs to. A send goes to the
/// member active when it starts, for every attachment post, the prompt, and a retry; the
/// guest cannot switch members while a send is out or files are staged (they were picked
/// for this member), and each member keeps its own unsent text.
public struct GuestFolderComposerScope: Equatable, Sendable {
    public private(set) var active: GuestFolderMember
    /// The member the send in flight goes to.
    public private(set) var sending: GuestFolderMember?
    private var drafts: [String: String] = [:]

    public enum Refusal: Equatable, Sendable {
        /// A send to this member is out.
        case sending(GuestFolderMember)
        /// Files staged for this member wait to be sent or removed.
        case stagedFiles(GuestFolderMember)

        public var message: String {
            switch self {
            case .sending(let member): return "Sending to \(member.name)…"
            case .stagedFiles(let member): return "Send or remove the files for \(member.name) first."
            }
        }
    }

    public init(active: GuestFolderMember) {
        self.active = active
    }

    /// Why switching away from the active member is refused now, or nil.
    public func refusal(stagedFiles: Int) -> Refusal? {
        if let sending { return .sending(sending) }
        if stagedFiles > 0 { return .stagedFiles(active) }
        return nil
    }

    /// Makes `next` active, keeping `draft` as the current member's unsent text, and returns
    /// `next`'s own unsent text. Nil, changing nothing, when `next` is already active or
    /// switching is refused (`refusal`).
    public mutating func switchTo(_ next: GuestFolderMember, draft: String, stagedFiles: Int) -> String? {
        guard next.target != active.target, refusal(stagedFiles: stagedFiles) == nil else { return nil }
        drafts[active.target] = draft.isEmpty ? nil : draft
        active = next
        return drafts.removeValue(forKey: next.target) ?? ""
    }

    /// Starts a send and returns its destination: the member active now.
    public mutating func beginSend() -> GuestFolderMember {
        sending = active
        return active
    }

    public mutating func endSend() {
        sending = nil
    }

    /// The host lists the active member under `name` now.
    public mutating func renameActive(_ name: String) {
        guard !name.isEmpty, name != active.name else { return }
        if sending?.target == active.target { sending = sending?.renamed(name) }
        active = active.renamed(name)
    }
}

/// The member a folder share's Gram composer posts to.
public enum GuestFolderRecipient: Equatable, Sendable {
    /// A live member.
    case member(String)
    /// The guest's pick left the folder: shown as is until the guest picks again.
    case gone(String)
    /// The folder has no live member.
    case none

    /// The guest's pick (kept even after it leaves, so the composer never silently changes
    /// recipient), else the newest live sender, else the first live member.
    public static func resolve(picked: String?, live: [String], latestSender: String?) -> GuestFolderRecipient {
        if let picked {
            return live.contains(picked) ? .member(picked) : .gone(picked)
        }
        if let latestSender, live.contains(latestSender) { return .member(latestSender) }
        return live.first.map(GuestFolderRecipient.member) ?? .none
    }

    /// The recipient the guest saw, checked against a fresh listing. Never substitutes
    /// another member: a recipient no longer live, or none at all, throws.
    public static func validate(_ displayed: String?, live: [String], folder: String) throws -> String {
        guard let displayed, !displayed.isEmpty else { throw GuestFolderRecipientError.unchosen(folder: folder) }
        guard live.contains(displayed) else {
            throw GuestFolderRecipientError.left(member: displayed, folder: folder)
        }
        return displayed
    }

    /// The member name, live or gone.
    public var name: String? {
        switch self {
        case .member(let name), .gone(let name): return name
        case .none: return nil
        }
    }
}

public enum GuestFolderRecipientError: LocalizedError, Equatable, Sendable {
    case left(member: String, folder: String)
    case unchosen(folder: String)

    public var errorDescription: String? {
        switch self {
        case .left(let member, let folder): return "\(member) is no longer in folder \(folder). Choose another agent."
        case .unchosen(let folder): return "Choose an agent in folder \(folder)."
        }
    }
}

extension GuestPushRoute {
    /// The folder member this push is about, in the live roster: by its target when the
    /// push names one, else by its agent name. Nil when the roster does not list that
    /// member (it left the folder, or has not appeared yet); never another member.
    public func folderMember(in agents: [AgentInfo]) -> AgentInfo? {
        if let target, !target.isEmpty {
            return agents.first { $0.terminalID == target || $0.paneID == target }
        }
        if let agentName, !agentName.isEmpty {
            return agents.first { $0.name == agentName }
        }
        return nil
    }
}

extension AgentFolder {
    /// The member names a guest of this folder would see now, in folder order: agents in
    /// `rows` with a live pane that are local, not archived, not moving between sessions,
    /// and named in `members` (the host's guest eligibility rule).
    public func guestVisibleMembers(in rows: [AgentRow]) -> [String] {
        let eligible = Set(rows.lazy
            .filter { $0.isLive && $0.info.machineID == nil && !$0.info.isArchived && $0.info.sessionTransfer == nil }
            .compactMap(\.info.name))
        var seen = Set<String>()
        return members.filter { eligible.contains($0) && seen.insert($0).inserted }
    }
}
