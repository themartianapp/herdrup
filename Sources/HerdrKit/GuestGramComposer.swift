import Foundation

/// Where a guest's Gram goes: one share, and for a folder share one member by terminal.
public struct GuestGramDestination: Equatable, Sendable {
    public let grant: String
    /// The folder member, by terminal; nil for an agent share.
    public let member: GuestFolderMember?

    public init(grant: String, member: GuestFolderMember? = nil) {
        self.grant = grant
        self.member = member
    }
}

/// What the Gram composer sees of the inbox when it names its recipient.
public struct GuestGramComposerContext {
    /// The shares with Gram in the open feed.
    public let grants: [String]
    /// The share a new message goes to by default (`GuestGramMerge.defaultTarget`).
    public let defaultGrant: String?
    public let isFolder: (String) -> Bool
    /// A folder share's live members as last listed.
    public let members: (String) -> [GuestFolderMember]

    public init(grants: [String], defaultGrant: String?, isFolder: @escaping (String) -> Bool,
                members: @escaping (String) -> [GuestFolderMember]) {
        self.grants = grants
        self.defaultGrant = defaultGrant
        self.isFolder = isFolder
        self.members = members
    }
}

/// The Gram composer's recipient. Until a draft begins it follows the guest's explicit choice
/// (the To menu, the member menu, Reply), else the feed's default. The draft's first character
/// pins the destination it shows, share and member together: from then on only the guest
/// changes it (a pick, Reply, or clearing the draft). A newer Gram from another share, a
/// roster change or a rename never moves a pinned draft; a pinned member that leaves the
/// folder shows as gone and Send waits for a new pick.
public struct GuestGramComposer: Equatable, Sendable {
    /// How a choice names a folder member.
    public enum Member: Equatable, Sendable {
        /// An agent share; for a folder, its only live member (several need a pick).
        case automatic
        /// This member, by terminal.
        case picked(GuestFolderMember)
        /// The guest must choose (a Reply to a row that names its member only by name).
        case required
    }

    private struct Choice: Equatable, Sendable {
        let grant: String
        let member: Member
    }

    /// What the composer would post to now.
    public enum Recipient: Equatable, Sendable {
        /// No share to post to.
        case none
        case agent(grant: String)
        case folder(grant: String, GuestFolderRecipient)
        /// The draft's share no longer shares its Gram: Send waits for another pick.
        case unavailable(grant: String)

        public var grant: String? {
            switch self {
            case .none: return nil
            case .agent(let grant), .folder(let grant, _), .unavailable(let grant): return grant
            }
        }

        /// The folder member state, for a folder share.
        public var folder: GuestFolderRecipient? {
            if case .folder(_, let recipient) = self { return recipient }
            return nil
        }

        /// Where Send posts; nil while Send is unavailable.
        public var destination: GuestGramDestination? {
            switch self {
            case .agent(let grant): return GuestGramDestination(grant: grant)
            case .folder(let grant, let recipient):
                return recipient.sendable.map { GuestGramDestination(grant: grant, member: $0) }
            case .none, .unavailable: return nil
            }
        }

        /// Why Send is unavailable, for the composer's error line (`label` names the share);
        /// nil when it can send.
        public func problem(label: String) -> String? {
            switch self {
            case .none, .agent: return nil
            case .folder(_, let recipient): return recipient.problem(folder: label)
            case .unavailable: return "\(label) no longer shares Gram. Choose another recipient."
            }
        }
    }

    /// The guest's explicit choice; dropped when its share leaves the feed.
    private var choice: Choice?
    /// The destination frozen when the draft began.
    private var pin: Choice?

    public init() {}

    /// A draft is in progress and holds its destination.
    public var isPinned: Bool { pin != nil }

    public func recipient(_ context: GuestGramComposerContext) -> Recipient {
        let current = pin ?? choice.flatMap { context.grants.contains($0.grant) ? $0 : nil }
        guard let grant = current?.grant ?? context.defaultGrant else { return .none }
        guard context.grants.contains(grant) else { return .unavailable(grant: grant) }
        guard context.isFolder(grant) else { return .agent(grant: grant) }
        let live = context.members(grant)
        switch current?.member ?? .automatic {
        case .automatic: return .folder(grant: grant, .resolve(picked: nil, live: live))
        case .picked(let member): return .folder(grant: grant, .resolve(picked: member, live: live))
        case .required: return .folder(grant: grant, live.isEmpty ? .none : .unchosen)
        }
    }

    /// The draft changed: its first character pins what the composer shows; clearing it
    /// releases the pin.
    public mutating func draftChanged(isEmpty: Bool, _ context: GuestGramComposerContext) {
        if isEmpty {
            pin = nil
        } else if pin == nil {
            pin = frozen(context)
        }
    }

    /// The guest chose a share in the To menu.
    public mutating func pickGrant(_ grant: String, _ context: GuestGramComposerContext) {
        choice = Choice(grant: grant, member: .automatic)
        if pin != nil { pin = frozen(context) }
    }

    /// The guest chose a member of the folder share `grant`.
    public mutating func pickMember(_ member: GuestFolderMember, in grant: String) {
        choice = Choice(grant: grant, member: .picked(member))
        if pin != nil { pin = choice }
    }

    /// Reply on a row of `grant`. The host's guest Gram rows name their agent only by name,
    /// which another terminal may carry now, so a folder Reply asks the guest to choose.
    public mutating func reply(to grant: String, isFolder: Bool) {
        choice = Choice(grant: grant, member: isFolder ? .required : .automatic)
        if pin != nil { pin = choice }
    }

    /// The feed's shares changed: a choice whose share left is dropped (herdrup#731), not kept
    /// for when it returns. A pinned draft keeps its share and shows it unavailable.
    public mutating func sharesChanged(_ grants: [String]) {
        if let choice, !grants.contains(choice.grant) { self.choice = nil }
    }

    /// What the composer shows now, without a pin, as a destination that no longer follows
    /// the default.
    private func frozen(_ context: GuestGramComposerContext) -> Choice? {
        var unpinned = self
        unpinned.pin = nil
        switch unpinned.recipient(context) {
        case .none, .unavailable: return nil
        case .agent(let grant): return Choice(grant: grant, member: .automatic)
        case .folder(let grant, let recipient):
            return Choice(grant: grant, member: recipient.shown.map(Member.picked) ?? .required)
        }
    }
}
