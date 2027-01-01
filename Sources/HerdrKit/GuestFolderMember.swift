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

    /// The live members a folder share's `agent.list` reply lists, by terminal: none once the
    /// folder is deleted (`deleted` adds what the guest already knows, for a reply without the
    /// folder object).
    public static func roster(in listing: AgentListing, deleted: Bool = false) -> [GuestFolderMember] {
        (listing.folder?.deleted ?? deleted) ? [] : listing.agents.map(GuestFolderMember.init(agent:))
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
    /// The folder has live members but none is chosen: Send waits for the guest's pick.
    case unchosen
    /// The folder has no live member to pick.
    case none

    /// The guest's pick, matched by terminal in the live roster (a renamed member keeps it,
    /// a member that left stays shown as gone). With no pick, the folder's only live member;
    /// with several, none until the guest picks. A name (a Gram's sender, a historical row) is
    /// never matched against the roster: another terminal can carry it now.
    public static func resolve(picked: GuestFolderMember?, live: [GuestFolderMember]) -> GuestFolderRecipient {
        if let picked {
            return picked.current(in: live).map(GuestFolderRecipient.member) ?? .gone(picked)
        }
        switch live.count {
        case 0: return .none
        case 1: return .member(live[0])
        default: return .unchosen
        }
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
        case .unchosen, .none: return nil
        }
    }

    /// Why Send is unavailable, for the composer's error line; nil for a live member.
    public func problem(folder: String) -> String? {
        switch self {
        case .member: return nil
        case .gone(let member):
            return GuestFolderRecipientError.left(member: member.name, folder: folder).errorDescription
        case .unchosen: return GuestFolderRecipientError.unchosen(folder: folder).errorDescription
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
    public private(set) var pendingRoute: PendingRoute?
    private var opens = 0
    private var taps = 0

    /// One tap of a notification: a later tap, even for the same route, is another.
    public struct PendingRoute: Equatable, Sendable {
        public let route: GuestPushRoute
        fileprivate let tap: Int
    }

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

    /// The guest chose `member` in the folder list. A notification still waiting for its
    /// roster is dropped: the guest's newer choice stands.
    public mutating func open(_ member: GuestFolderMember) {
        open = member
        opens += 1
        pendingRoute = nil
    }

    /// The pane closed (back, or another screen took over).
    public mutating func close() {
        open = nil
    }

    /// The share lost access before a roster could answer a tapped notification: drop the
    /// pending route so the home is no longer held waiting for a roster that will never arrive.
    public mutating func accessLost() {
        pendingRoute = nil
    }

    /// A notification for this folder was tapped: whatever pane is open closes now, and the
    /// route waits for a roster fetched after the tap.
    public mutating func notificationTapped(_ route: GuestPushRoute) {
        open = nil
        taps += 1
        pendingRoute = PendingRoute(route: route, tap: taps)
    }

    /// A roster landed that was asked for while `askedFor` was pending. Opens the notified
    /// member's pane by terminal, or shows the folder list when the roster does not list it
    /// (or the folder was deleted). Nil, changing nothing, when no tap was pending for this
    /// roster (none was, a newer tap replaced it, or the guest opened a member since).
    public mutating func rosterLanded(_ agents: [AgentInfo], askedFor: PendingRoute?,
                                      deleted: Bool) -> Landing? {
        guard let askedFor, pendingRoute == askedFor else { return nil }
        pendingRoute = nil
        guard !deleted, let matched = askedFor.route.folderMember(in: agents) else {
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
    /// The agents a guest of this folder would see now, in folder order: agents in `rows`
    /// with a live pane that are local, not archived, not moving between sessions, and named
    /// in `members` (the host's guest eligibility rule).
    public func guestVisibleAgents(in rows: [AgentRow]) -> [AgentInfo] {
        var eligible: [String: AgentInfo] = [:]
        for row in rows where row.isLive && row.info.machineID == nil && !row.info.isArchived
            && row.info.sessionTransfer == nil {
            if let name = row.info.name, eligible[name] == nil { eligible[name] = row.info }
        }
        return members.compactMap { eligible.removeValue(forKey: $0) }
    }

    /// How many of its agents sleep (archived) in `rows`: a guest sees them only once awake.
    public func asleepCount(in rows: [AgentRow]) -> Int {
        let asleep = rows.filter { $0.info.machineID == nil && $0.info.isArchived }.compactMap(\.info.name)
        return Set(asleep).intersection(members)
            .subtracting(guestVisibleAgents(in: rows).compactMap(\.name)).count
    }
}
