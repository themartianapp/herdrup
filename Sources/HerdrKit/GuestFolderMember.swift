import Foundation

/// One live agent of a shared folder as a guest addresses it. Its identity is `target`, the
/// terminal it runs in (`terminal_id`, else the pane on an older host that lists none): every
/// write to the member (prompt, attachment and Gram posts, retries) goes there, and the host
/// accepts it in `gram.post`'s `to`. `name` is display only: the owner can rename the agent,
/// or give its name to another terminal, without changing which member this is.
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

    /// Whether `agent` is this member: the same terminal, whatever it is called now.
    public func isListed(as agent: AgentInfo) -> Bool {
        agent.terminalID == target || agent.paneID == target
    }

    /// This member in a fresh roster, under the name the host lists it by now; nil when the
    /// roster no longer lists its terminal. Never another member with the same name.
    public func current(in roster: [GuestFolderMember]) -> GuestFolderMember? {
        roster.first { $0.target == target }
    }
}

/// The member a folder share's Gram composer posts to: one value that drives the composer's
/// label, its error line and whether Send is enabled.
public enum GuestFolderRecipient: Equatable, Sendable {
    /// A live member, under its current name.
    case member(GuestFolderMember)
    /// The guest's pick is no longer in the folder: shown as is, and Send waits for a new pick.
    case gone(GuestFolderMember)
    /// The folder has no live member to pick.
    case none

    /// The guest's pick, matched by terminal in the live roster (a renamed member keeps it,
    /// a member that left stays shown as gone), else the newest live sender, else the first
    /// live member.
    public static func resolve(picked: GuestFolderMember?, live: [GuestFolderMember],
                               latestSender: String?) -> GuestFolderRecipient {
        if let picked {
            return picked.current(in: live).map(GuestFolderRecipient.member) ?? .gone(picked)
        }
        if let latestSender, let sender = live.first(where: { $0.name == latestSender }) {
            return .member(sender)
        }
        return live.first.map(GuestFolderRecipient.member) ?? .none
    }

    /// The recipient the guest saw, checked by terminal against a fresh roster. Never
    /// substitutes another member, even one now listed under the same name: a recipient no
    /// longer listed, or none at all, throws and the caller keeps the draft.
    public static func validate(_ displayed: GuestFolderMember?, live: [GuestFolderMember],
                                folder: String) throws -> GuestFolderMember {
        guard let displayed else { throw GuestFolderRecipientError.unchosen(folder: folder) }
        guard let current = displayed.current(in: live) else {
            throw GuestFolderRecipientError.left(member: displayed.name, folder: folder)
        }
        return current
    }

    /// The live member Send posts to; nil when it is gone or there is none.
    public var sendable: GuestFolderMember? {
        if case .member(let member) = self { return member }
        return nil
    }

    /// The member the composer names, live or gone.
    public var shown: GuestFolderMember? {
        switch self {
        case .member(let member), .gone(let member): return member
        case .none: return nil
        }
    }

    /// Why Send is unavailable, for the composer's error line; nil for a live member.
    public func problem(folder: String) -> String? {
        switch self {
        case .member: return nil
        case .gone(let member):
            return GuestFolderRecipientError.left(member: member.name, folder: folder).errorDescription
        case .none: return GuestFolderRecipientError.empty(folder: folder).errorDescription
        }
    }
}

public enum GuestFolderRecipientError: LocalizedError, Equatable, Sendable {
    case left(member: String, folder: String)
    case unchosen(folder: String)
    case empty(folder: String)

    public var errorDescription: String? {
        switch self {
        case .left(let member, let folder): return "\(member) is no longer in folder \(folder). Choose another agent."
        case .unchosen(let folder): return "Choose an agent in folder \(folder)."
        case .empty(let folder): return "There are no live agents in folder \(folder) to send to."
        }
    }
}

/// Which folder member a guest's folder share shows, owned by the folder's home screen. A
/// pane shows exactly one member for its whole life: choosing another member, or tapping a
/// notification, closes it and opens a new pane (`paneIdentity` changes on every open), so
/// nothing in an open pane can be retargeted to another terminal.
public struct GuestFolderNavigation: Equatable, Sendable {
    /// The member whose pane is open; nil shows the folder list.
    public private(set) var open: GuestFolderMember?
    /// A tapped notification waiting for a roster asked for after it arrived.
    public private(set) var pendingRoute: GuestPushRoute?
    private var opens = 0

    public enum Landing: Equatable, Sendable {
        /// The notified member's pane opened.
        case opened(GuestFolderMember)
        /// The roster does not list the notified member: the folder list shows.
        case list
    }

    public init() {}

    /// The open pane's view identity: a new one for every open, so SwiftUI never reuses a
    /// pane (or any state in it) across members, or across two opens of the same member.
    public var paneIdentity: String? {
        open.map { "\($0.target)#\(opens)" }
    }

    /// The guest chose `member` in the folder list.
    public mutating func open(_ member: GuestFolderMember) {
        open = member
        opens += 1
    }

    /// The pane closed (back, or another screen took over).
    public mutating func close() {
        open = nil
    }

    /// A notification for this folder was tapped: whatever pane is open closes now, and the
    /// route waits for a roster fetched after the tap.
    public mutating func notificationTapped(_ route: GuestPushRoute) {
        open = nil
        pendingRoute = route
    }

    /// A roster landed that was asked for while `askedFor` was pending. Opens the notified
    /// member's pane by terminal, or shows the folder list when the roster does not list it
    /// (or the folder was deleted). Nil, changing nothing, when no route was pending for this
    /// roster (none was, or a newer tap replaced it).
    public mutating func rosterLanded(_ agents: [AgentInfo], askedFor: GuestPushRoute?,
                                      deleted: Bool) -> Landing? {
        guard let askedFor, pendingRoute == askedFor else { return nil }
        pendingRoute = nil
        guard !deleted, let matched = askedFor.folderMember(in: agents) else {
            open = nil
            return .list
        }
        let member = GuestFolderMember(agent: matched)
        open(member)
        return .opened(member)
    }
}

extension GuestPushRoute {
    /// The folder member this push is about, in the live roster, by the terminal the push
    /// names. Nil when the push names no terminal or the roster does not list it (it left the
    /// folder, or has not appeared yet); never another member, even one with the push's name.
    public func folderMember(in agents: [AgentInfo]) -> AgentInfo? {
        guard let target, !target.isEmpty else { return nil }
        return agents.first { $0.terminalID == target || $0.paneID == target }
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
