import Combine
import SwiftUI
import HerdrKit

/// One live connection to a shared machine: the relay client, this phone's key, and what
/// the host offers this guest (learned from each call's hello).
struct GuestConnection {
    let client: HerdrClient
    let fingerprint: String
    let features: GuestFeaturesModel
    let agentBinding: GuestAgentBindingModel

    init(client: HerdrClient, fingerprint: String, features: GuestFeaturesModel = GuestFeaturesModel(),
         agentBinding: GuestAgentBindingModel = GuestAgentBindingModel()) {
        self.client = client
        self.fingerprint = fingerprint
        self.features = features
        self.agentBinding = agentBinding
    }

    /// Connects over the relay with this install's device key. Constructing the
    /// transport does not dial; each call opens its own relay socket. An account-bound
    /// share takes the signed-in account's statements for its hellos.
    static func open(_ access: GuestAccess) throws -> GuestConnection {
        let identity = try GuestDevice.identity()
        let features = GuestFeaturesModel()
        let agentBinding = GuestAgentBindingModel()
        let contentCache = AppContentCache.scope(for: access)
        let shareID = access.id
        let notifyBinding = agentBinding.sink { binding in
            _ = SharedMachinesStore.shared.rebind(id: shareID, to: binding)
        }
        let transport = access.transport(
            identity: identity, statements: AccountGuestStatements(),
            onFeatures: features.sink(),
            onAgentBinding: { binding in
                contentCache.updateSharedAgent(target: binding.target, name: binding.name)
                notifyBinding(binding)
            },
            onFolderInfo: { folder in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        _ = SharedMachinesStore.shared.updateFolder(id: shareID, folder: folder)
                    }
                }
            })
        // The share's own cache scope: its one agent (or folder's live agents), nothing else.
        return GuestConnection(client: HerdrClient(transport: transport, contentCache: contentCache),
                               fingerprint: identity.fingerprint, features: features,
                               agentBinding: agentBinding)
    }
}

/// The signed-in account's statements (`HerdrUpAccount.statements`) for account-bound
/// shares. Signed out, the cache's session throws `AccountError.signedOut`, which the
/// share's calls report as `GuestError.accountStatement(.signedOut)`.
struct AccountGuestStatements: GuestStatementSource {
    func statement(for host: String) async throws -> StatementCache.Statement {
        let cache = await MainActor.run { HerdrUpAccount.shared.statements }
        return try await cache.statement(for: host)
    }
}

/// Screen G2: a guest's home. One machine, only the shared agent, and three tabs
/// (Agents, Gram when an owner shares it, Settings); nothing about the owner's fleet. The
/// Gram tab is the guest's one inbox across every shared agent (#697).
struct GuestHomeView: View {
    let access: GuestAccess
    let connect: () throws -> GuestConnection
    /// Back to the machine list; nil when this share is the only thing on the phone.
    let onBack: (() -> Void)?
    /// Settings › Connect your own machine: closes the share onto the machine list with its
    /// owner setup open. Nil where no machine list sits behind the share.
    let onConnectOwnMachine: (() -> Void)?
    /// Called after the share was removed (Leave, or Remove from the row or its menu).
    let onLeave: () -> Void
    /// Where the row posts its state in a word or two ("omp · idle", "unavailable"), for
    /// the machine's Settings list; nil when nothing lists it.
    let statusBoard: GuestShareStatusBoard?
    let pollInterval: Duration
    let embedded: Bool
    /// The guest's Gram inbox, for the Gram tab and the agent page's Gram button.
    @ObservedObject var inbox: GuestGramInbox
    /// Embedded in a machine's list: the parent's Gram tab opens on this agent.
    let onOpenGram: ((GuestAccess) -> Void)?

    enum Tab: Hashable { case agents, gram, settings }

    private enum Status: Equatable {
        case loading
        /// The shared agent's row; nil when the host lists no agent (it exited, or the
        /// pane runs something else), which renders as "isn't running", not as gone.
        case live(AgentRow?)
        /// Live folder share listing: current members (possibly empty) and whether deleted.
        case liveFolder([AgentRow], deleted: Bool)
        case offline
        case lost(String)
        case failed(String)
    }

    @State private var connection: GuestConnection?
    @State private var connectError: String?
    @State private var status: Status = .loading
    /// Live folder metadata from `agent.list` for a dynamic folder share.
    @State private var liveFolder: GuestFolderInfo?
    /// Selected member agent when opening `GuestPaneView` from a dynamic folder share.
    @State private var selectedFolderAgent: AgentInfo?
    /// The shared agent's picture as the owner chose it (herdrup#538); read-only here.
    @State private var avatars = AgentAvatarDirectory()
    @State private var tab: Tab = .agents
    @State private var showingPane = false
    /// The agent screen's tab; a tapped push picks it.
    @State private var paneTab: GuestPaneTab = .terminal
    @State private var confirmingRemove = false
    /// A tapped Gram push waiting for the inbox to learn this host shares Gram.
    @State private var pendingGram = false
    /// A tapped non-Gram folder push waiting for the first `agent.list` to resolve its member.
    @State private var pendingFolderPushRoute: GuestPushRoute?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Observed so a Text size change re-renders at the new `Typography.scale`.
    @AppStorage("ui.fontScale") private var uiFontScale: Double = 1.0

    /// Latest persisted view of this share (picks up live folder renames / deletions).
    private var liveAccess: GuestAccess {
        SharedMachinesStore.shared.access(id: access.id) ?? access
    }

    private var folderTitle: String {
        if let name = liveFolder?.name, !name.isEmpty { return name }
        return liveAccess.displayTitle
    }

    private var folderDeleted: Bool {
        liveFolder?.deleted ?? liveAccess.folderDeleted
    }

    private var folderLiveAgents: [AgentInfo] {
        if case .liveFolder(let rows, _) = status { return rows.map(\.info) }
        return []
    }

    private func matchFolderAgent(for route: GuestPushRoute, in agents: [AgentInfo]) -> AgentInfo? {
        agents.first { agent in
            if let t = route.target, !t.isEmpty, agent.terminalID == t || agent.paneID == t { return true }
            if let n = route.agentName, !n.isEmpty, agent.name == n { return true }
            return false
        } ?? agents.first
    }

    init(access: GuestAccess, connect: @escaping () throws -> GuestConnection,
         inbox: GuestGramInbox, onOpenGram: ((GuestAccess) -> Void)? = nil,
         pollInterval: Duration = .seconds(5), embedded: Bool = false,
         onBack: (() -> Void)?, onConnectOwnMachine: (() -> Void)? = nil,
         onLeave: @escaping () -> Void, statusBoard: GuestShareStatusBoard? = nil) {
        self.access = access
        self.connect = connect
        self.inbox = inbox
        self.onOpenGram = onOpenGram
        self.pollInterval = pollInterval
        self.embedded = embedded
        self.onBack = onBack
        self.onConnectOwnMachine = onConnectOwnMachine
        self.onLeave = onLeave
        self.statusBoard = statusBoard
    }

    /// This agent's Gram is in the inbox: the agent page offers its Gram button.
    private var hasGram: Bool { inbox.shares.contains { $0.id == access.id } }

    /// The agent page's Gram button, and a tapped Gram push: the Gram tab, on this agent.
    private func openGram() {
        inbox.selection = .grant(access.id)
        showingPane = false
        if embedded {
            onOpenGram?(access)
        } else {
            tab = .gram
        }
    }

    private func pane(_ connection: GuestConnection, close: @escaping () -> Void) -> some View {
        let base = liveAccess
        let current: GuestAccess
        if base.isFolder, let member = selectedFolderAgent {
            current = base.forFolderMember(member)
        } else {
            current = base.effective(with: connection.agentBinding.current ?? connection.agentBinding.latest)
        }
        return GuestPaneView(client: connection.client, access: current, features: connection.features,
                             agentBinding: connection.agentBinding,
                             initialFolderSiblings: base.isFolder ? folderLiveAgents : [],
                             tab: $paneTab, gramUnread: inbox.unread(current.id),
                             onOpenGram: hasGram ? { openGram() } : nil,
                             // The machine home's probes cover the inline pane; a full-screen cover
                             // (embedded) hides them, so the pane draws its own there.
                             callProbes: embedded, onClose: close)
            // Keyed to the share id (plus selected folder member when browsing a folder share)
            // so a live single-agent target rebind preserves unsent drafts while switching folder
            // members opens a clean pane for the newly selected agent.
            .id(base.isFolder ? "\(current.id)|\(current.agentTarget)" : current.id)
    }

    var body: some View {
        let _ = uiFontScale
        Group {
            if embedded {
                content
                    .fullScreenCover(isPresented: $showingPane) {
                        if let connection { pane(connection) { showingPane = false } }
                    }
            } else {
                ZStack {
            TabView(selection: $tab) {
                agentsTab
                    .tag(Tab.agents)
                    .tabItem { Label("Agents", systemImage: "square.grid.2x2.fill") }
                if !inbox.shares.isEmpty {
                    GuestGramTab(inbox: inbox, active: tab == .gram && !showingPane)
                        .tag(Tab.gram)
                        .tabItem { Label("Gram", systemImage: "bubble.left.and.bubble.right") }
                        .badge(inbox.unreadTotal)
                }
                SettingsView(mode: .guest(GuestSettingsShare(access: liveAccess, fingerprint: connection?.fingerprint,
                                                            client: connection?.client, onLeave: leave,
                                                            onConnectOwnMachine: onConnectOwnMachine)),
                             agents: [], host: liveAccess.machineLabel)
                    .tag(Tab.settings)
                    .tabItem { Label("Settings", systemImage: "gearshape") }
            }
            .tint(Palette.text)
            if showingPane, let connection {
                pane(connection) {
                    withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { showingPane = false }
                }
                .transition(!AppMotion.allowed ? .identity : (reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity)))
                .zIndex(1)
            }
                }
            }
        }
        .task { await poll() }
        .onChange(of: statusSummary, initial: true) { _, summary in
            statusBoard?.summaries[access.id] = summary
        }
        // Each connection registers this phone's push token with the host once it learns the
        // host's features, so the host holds the current token and Gram preference.
        .onReceive(connection?.features.$current.eraseToAnyPublisher()
                   ?? Empty().eraseToAnyPublisher()) { features in
            guard let features, let client = connection?.client else { return }
            Task { await GuestPushCenter.shared.connected(access, client: client, features: features) }
        }
        // A tapped push for this share: the Gram tab on this agent for a Gram (once the
        // inbox knows the host shares it), else the terminal.
        .onReceive(PushCenter.shared.$pendingGuest) { route in
            guard let route, route.access(in: [access]) != nil else { return }
            PushCenter.shared.pendingGuest = nil
            if route.kind == .gram {
                pendingGram = true
                if hasGram { pendingGram = false; openGram() }
            } else {
                tab = .agents
                paneTab = .terminal
                if liveAccess.isFolder {
                    if let matched = matchFolderAgent(for: route, in: folderLiveAgents) {
                        selectedFolderAgent = matched
                        showingPane = true
                    } else {
                        pendingFolderPushRoute = route
                    }
                } else {
                    showingPane = true
                }
            }
        }
        .onChange(of: hasGram) { _, has in
            guard has, pendingGram else { return }
            pendingGram = false
            openGram()
        }
        .environment(avatars)
    }

    private var agentsTab: some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(spacing: 0) {
                        sharedBy
                        content
                        GuestShellStyle.note {
                            Text("You can see only the agents \(access.ownerName) shares with you.")
                        }
                        .padding(.top, 18)
                        if access.accountBound { accountLine.padding(.top, 10) }
                    }
                    .padding(.bottom, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
                .refreshable { await load() }
            }
        }
        .toolbar(showingPane ? .hidden : .automatic, for: .tabBar)
    }

    /// A share added to the HerdrUp account (#700) says so once, quietly: a dashed hairline,
    /// dim text, nothing to tap.
    private var accountLine: some View {
        let account = HerdrUpAccount.shared.email.map { " (\($0))" } ?? ""
        let target = liveAccess.isFolder ? "folder \(folderTitle)" : liveAccess.displayTitle
        return Text("In your HerdrUp account\(account). Sign in on your other devices and \(target) is there, no new invite.")
            .font(Typography.app(13)).foregroundStyle(Palette.textDim)
            .lineSpacing(2.75)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 13.5)
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .padding(.horizontal, 16)
            .accessibilityIdentifier("guest-home-account-line")
    }

    /// The owner's Agents bar: a small centred title, Back in its capsule. In an iPad window
    /// Back joins the right-hand capsule, clear of the window controls (`SectionBackSlot`).
    private var header: some View {
        SectionTopBar(title: "Agents", leading: {
            if onBack != nil { SectionBackSlot(.leading) { backButton } }
        }) {
            if onBack != nil { SectionBackSlot(.trailing) { backButton } }
        }
    }

    private var backButton: some View {
        SectionBarButton(icon: "chevron.left", label: "Machines", identifier: "guest-home-back") {
            onBack?()
        }
    }

    /// Whose machine this is, where the owner's roster has its search field; it scrolls
    /// away with the list.
    private var sharedBy: some View {
        let subtitle: String
        if liveAccess.isFolder {
            if folderDeleted {
                subtitle = "Shared by \(liveAccess.ownerName) · Folder \(folderTitle) · deleted"
            } else if case .liveFolder(let rows, _) = status {
                let noun = rows.count == 1 ? "agent" : "agents"
                subtitle = "Shared by \(liveAccess.ownerName) · Folder \(folderTitle) · \(rows.count) \(noun)"
            } else {
                subtitle = "Shared by \(liveAccess.ownerName) · Folder \(folderTitle)"
            }
        } else {
            subtitle = "Shared by \(liveAccess.ownerName) · 1 agent"
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(liveAccess.machineLabel)
                .font(Typography.app(20, .bold)).tracking(-0.2)
                .foregroundStyle(Palette.text).lineLimit(1)
                .accessibilityIdentifier("guest-home-title")
            Text(subtitle)
                .font(Typography.app(14)).foregroundStyle(Palette.textDim)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 10)
    }

    /// The share's state, with removal in every state: a long-press menu on whatever shows,
    /// and the Remove share button where the agent is unavailable or access was lost. Both
    /// confirm before the share goes.
    private var content: some View {
        let targetName = liveAccess.isFolder ? "folder \(folderTitle)" : liveAccess.displayTitle
        return stateContent
            .stableContextMenu {
                StableMenuItem("Remove share", systemImage: "trash", role: .destructive) {
                    confirmingRemove = true
                }
            }
            .confirmationDialog("Remove \(targetName)?", isPresented: $confirmingRemove,
                                titleVisibility: .visible) {
                Button("Remove share", role: .destructive) { leave() }
                Button("Cancel", role: .cancel) {}
            } message: {
                if case .lost(let why) = status {
                    Text(why)
                } else {
                    Text("To see \(targetName) again you'll need a new invite from \(liveAccess.ownerName).")
                }
            }
    }

    @ViewBuilder
    private var stateContent: some View {
        let targetName = liveAccess.isFolder ? "folder \(folderTitle)" : liveAccess.displayTitle
        Group {
            if let connectError {
                message(icon: "key.slash", title: "\(targetName): key unavailable", body: connectError)
                    .transition(AppMotion.opacityTransition)
            } else {
                switch status {
                case .loading:
                    AgentRowsSkeleton(sidebar: false, rows: liveAccess.isFolder ? 2 : 1)
                        .transition(AppMotion.opacityTransition)
                case .live(let row):
                    HStack(spacing: 0) {
                        Button {
                            AppHaptics.impact(.light)
                            withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { showingPane = true }
                        } label: {
                            agentRow(row, name: liveAccess.agentName)
                        }
                        .buttonStyle(.listRow)
                        .accessibilityIdentifier("guest-agent-row")
                        if !Self.isRunning(row) {
                            removeShareButton.padding(.trailing, 16)
                        }
                    }
                    // The divider starts where the text starts, not under the avatar, and runs
                    // under the Remove share button too.
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Palette.hairline).frame(height: 1 / displayScale)
                            .padding(.leading, 20 + DesignTokens.Size.avatarPhone + 12)
                            .padding(.trailing, 16)
                    }
                    .transition(AppMotion.opacityTransition)
                case .liveFolder(let rows, let deleted):
                    folderContent(rows: rows, deleted: deleted)
                        .transition(AppMotion.opacityTransition)
                case .offline:
                    message(icon: "wifi.slash", title: "\(liveAccess.machineLabel) is offline",
                            body: "\(targetName) will show here again when the machine is back.")
                        .transition(AppMotion.opacityTransition)
                case .lost(let why):
                    message(icon: "person.crop.circle.badge.xmark", title: "\(targetName): access removed", body: why) {
                        removeShareButton.padding(.top, 6)
                    }
                    .transition(AppMotion.opacityTransition)
                case .failed(let why):
                    message(icon: "exclamationmark.triangle", title: "Can't reach \(targetName)", body: why)
                        .transition(AppMotion.opacityTransition)
                }
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: status)
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: connectError != nil)
    }

    @ViewBuilder
    private func folderContent(rows: [AgentRow], deleted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if embedded {
                HStack(spacing: DesignTokens.Space.stackMedium) {
                    Image(systemName: "folder")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.textDim)
                    Text(folderTitle)
                        .font(Typography.app(14, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    Text(deleted ? "Deleted" : (rows.count == 1 ? "1 agent" : "\(rows.count) agents"))
                        .font(Typography.machine(12))
                        .foregroundStyle(Palette.textFaint)
                }
                .padding(.horizontal, DesignTokens.Space.rowLead).padding(.top, DesignTokens.Space.stackLarge)
                .padding(.bottom, DesignTokens.Space.stackSmall)
                .accessibilityIdentifier("guest-folder-header-\(liveAccess.folderID ?? "")")
            }
            if deleted {
                message(icon: "folder.badge.minus", title: "Folder deleted",
                        body: "\(liveAccess.ownerName) deleted the \(folderTitle) folder.") {
                    removeShareButton.padding(.top, 6)
                }
                .accessibilityIdentifier("guest-folder-deleted")
            } else if rows.isEmpty {
                message(icon: "folder", title: "No agents in this folder yet",
                        body: "Agents \(liveAccess.ownerName) moves into \(folderTitle) will appear here automatically.")
                    .accessibilityIdentifier("guest-folder-empty")
            } else {
                ForEach(rows) { row in
                    Button {
                        AppHaptics.impact(.light)
                        selectedFolderAgent = row.info
                        withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { showingPane = true }
                    } label: {
                        agentRow(row, name: row.info.name ?? row.title)
                    }
                    .buttonStyle(.listRow)
                    .accessibilityIdentifier("guest-folder-agent-\(row.info.name ?? row.id)")
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Palette.hairline).frame(height: 1 / displayScale)
                            .padding(.leading, 20 + DesignTokens.Size.avatarPhone + 12)
                            .padding(.trailing, 16)
                    }
                }
            }
        }
    }

    private var removeShareButton: some View {
        Button("Remove share") { confirmingRemove = true }
            .buttonStyle(.capsule(.secondary))
            .accessibilityIdentifier("guest-remove-share")
    }

    /// Whether the host lists the shared agent as running; otherwise its row reads
    /// "Agent unavailable".
    private static func isRunning(_ row: AgentRow?) -> Bool {
        row.map { $0.info.guestRunning != false } ?? false
    }

    /// The row's state in a word or two, for the machine's Settings list.
    private var statusSummary: String {
        if connectError != nil { return "key unavailable" }
        return switch status {
        case .loading: "connecting"
        case .live(let row): Self.isRunning(row) ? row.map(meta) ?? "running" : "unavailable"
        case .liveFolder(let rows, let deleted):
            if deleted { "folder deleted" }
            else if rows.isEmpty { "empty folder" }
            else { rows.count == 1 ? "1 agent" : "\(rows.count) agents" }
        case .offline: "offline"
        case .lost: "access removed"
        case .failed: "can't reach"
        }
    }

    /// The shared agent as a Messages-style row, like the owner's roster (#352): full width
    /// on the ground, the round avatar with its status badge, the name over the preview (the
    /// caller draws the inset divider). With no listed agent, or one the host reports as not
    /// the pane's foreground program, it reads "Agent unavailable" with a dimmed avatar.
    private func agentRow(_ row: AgentRow?, name: String) -> some View {
        let running = Self.isRunning(row)
        let group = running ? row?.group : nil
        return HStack(alignment: .center, spacing: 0) {
            Color.clear.frame(width: 20, height: 1)
            AgentAvatar(name: name,
                        badge: group.map(AgentAvatarBadge.init) ?? .none,
                        badgeLabel: group?.label ?? "Agent unavailable",
                        info: row?.info)
                .opacity(running ? 1 : 0.55)
                .padding(.trailing, 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 17 * Typography.scale, weight: .semibold))
                        .foregroundStyle(Palette.text).lineLimit(1)
                    Spacer(minLength: 6)
                    // Unavailable, the row's Remove share button stands where the chevron was.
                    if running || liveAccess.isFolder {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Palette.textFaint)
                            .accessibilityHidden(true)
                    }
                }
                // A waiting agent's preview reads in the primary colour, like an unread message.
                Text(running ? row.map(meta) ?? "" : "Agent unavailable")
                    .font(.system(size: 15 * Typography.scale))
                    .foregroundStyle(group == .needsYou ? Palette.text : Palette.textDim)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.trailing, 16)
            .frame(maxWidth: .infinity)
            .frame(height: 86 * max(1, Typography.scale), alignment: .center)
        }
        .contentShape(Rectangle())
    }

    /// The guest projection carries no cwd or title, so the preview is the agent kind and
    /// its state ("omp · working"), or the state alone when the kind is unknown.
    private func meta(_ row: AgentRow) -> String {
        [row.info.agent, row.group.label].compactMap { $0 }.joined(separator: " · ")
    }

    private func message<Extra: View>(
        icon: String, title: String, body: String, @ViewBuilder extra: () -> Extra = { EmptyView() }
    ) -> some View {
        VStack(spacing: 0) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold)).foregroundStyle(Palette.textDim)
                .frame(width: 46, height: 46)
                .background(Palette.surfaceRaised, in: Circle())
                .padding(.bottom, 12)
            Text(title)
                .font(Typography.app(17, .semibold)).foregroundStyle(Palette.text)
                .padding(.bottom, 6)
            Text(body)
                .font(Typography.app(14)).foregroundStyle(Palette.textDim).lineSpacing(3.5)
            extra()
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.vertical, 22)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Palette.hairline, lineWidth: 1))
        .padding(.horizontal, 24).padding(.top, 26)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("guest-home-message")
    }

    private func poll() async {
        do {
            connection = try connect()
        } catch {
            connectError = GuestDevice.describe(error, machine: access.machineLabel)
            return
        }
        while !Task.isCancelled {
            await load()
            if case .lost = status { return }
            try? await Task.sleep(for: pollInterval)
        }
    }

    private func load() async {
        guard let connection else { return }
        let client = connection.client
        let bindingModel = connection.agentBinding
        let baseAccess = liveAccess
        let shareID = access.id
        do {
            if baseAccess.isFolder || connection.features.current?.folder == true {
                let listing = try await client.agentListing()
                if let folder = listing.folder {
                    liveFolder = folder
                    SharedMachinesStore.shared.updateFolder(id: shareID, folder: folder)
                }
                let deleted = listing.folder?.deleted ?? liveFolder?.deleted ?? baseAccess.folderDeleted
                let rows = deleted ? [] : AgentList(agents: listing.agents).rows
                status = .liveFolder(rows, deleted: deleted)
                inbox.updateFolderMembers(grantID: shareID, members: deleted ? [] : listing.agents.compactMap(\.name))
                avatars.client = client
                avatars.update(agents: deleted ? [] : listing.agents)
                if let route = pendingFolderPushRoute {
                    pendingFolderPushRoute = nil
                    if !deleted, let matched = matchFolderAgent(for: route, in: rows.map(\.info)) {
                        tab = .agents
                        paneTab = .terminal
                        selectedFolderAgent = matched
                        showingPane = true
                    }
                }
                return
            }
            let outcome = try await GuestAccess.fetchSharedAgentListing(
                client: client,
                bindingState: bindingModel.state,
                currentAccess: { @MainActor in SharedMachinesStore.shared.access(id: shareID) ?? baseAccess },
                onBindingObserved: { @MainActor binding, revision in
                    bindingModel.commit(binding, at: revision, forID: shareID)
                })
            switch outcome {
            case .superseded:
                return
            case .resolved(let current, let agents, let shared, let bindingRevision):
                guard connection.agentBinding.revision == bindingRevision else { return }
                status = .live(shared.map { AgentRow(info: $0) })
                // The owner renamed the agent: the share follows it, saved for every screen.
                if let renamed = current.renamed(listing: agents) {
                    SharedMachinesStore.shared.update(renamed)
                    client.contentCache?.updateSharedAgent(target: renamed.agentTarget, name: renamed.agentName)
                    client.noteListedAgentRename(target: renamed.agentTarget, name: renamed.agentName)
                    connection.agentBinding.noteListedRename(
                        target: renamed.agentTarget, name: renamed.agentName, at: bindingRevision)
                }
                // The owner's picture for the shared agent (herdrup#538); guests never edit it.
                avatars.client = client
                avatars.update(agents: shared.map { [$0] } ?? [])
            }
        } catch is CancellationError {
            return
        } catch {
            let current = (SharedMachinesStore.shared.access(id: access.id) ?? access)
                .effective(with: connection.agentBinding.latest)
            guard let guest = GuestError.classify(error) else {
                status = .failed(GuestDevice.describe(error, machine: current.machineLabel))
                return
            }
            let targetName = current.isFolder ? "folder \(current.displayTitle)" : current.displayTitle
            if guest.isAccessLost {
                status = .lost("\(current.ownerName) no longer shares \(targetName) with you.")
            } else if guest == .hostOffline {
                status = .offline
            } else {
                status = .failed(GuestDevice.describe(guest, machine: current.machineLabel))
            }
        }
    }

    private func leave() {
        SharedMachinesStore.shared.remove(access)
        onLeave()
    }
}
