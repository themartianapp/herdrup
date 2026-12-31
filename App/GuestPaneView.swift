import Combine
import HerdrKit
import SwiftUI

/// A guest's view of the one agent shared with them: the live terminal, view only, and a
/// composer whose messages and files reach the agent under the guest's name. While the
/// agent waits on a menu or question the guest answers it as the owner would: the chat's
/// answer buttons, or the owner's menu keys under the terminal. When the owner shares the
/// agent's Gram, the Gram button opens the guest's Gram inbox on this agent (#697).
struct GuestPaneView: View {
    let client: HerdrClient
    let access: GuestAccess
    @ObservedObject var features: GuestFeaturesModel
    @ObservedObject var agentBinding: GuestAgentBindingModel
    @Binding var tab: GuestPaneTab
    /// This agent's unread Grams, for the Gram button's count.
    let gramUnread: Int
    /// Opens the Gram tab with this agent's row selected; nil where no Gram inbox exists.
    let onOpenGram: (() -> Void)?
    /// Opens Settings directly on the Voice page (e.g. from the Listen setup notice).
    let onOpenVoiceSettings: (() -> Void)?
    /// DEBUG: draw the `guest-forbidden-calls` / `guest-host-calls` probes. Off where the
    /// guest shell around the pane already draws them (`GuestGramProbes`), so each identifier
    /// is on screen once.
    let callProbes: Bool
    let onClose: () -> Void

    /// A folder share's `access` is one member's view (`GuestAccess.forFolderMember`): the
    /// pane shows that terminal for its whole life. Another member opens a new pane.
    init(client: HerdrClient, access: GuestAccess, features: GuestFeaturesModel,
         agentBinding: GuestAgentBindingModel = GuestAgentBindingModel(),
         tab: Binding<GuestPaneTab>, gramUnread: Int = 0, onOpenGram: (() -> Void)? = nil,
         onOpenVoiceSettings: (() -> Void)? = nil,
         callProbes: Bool = true, onClose: @escaping () -> Void) {
        let initial = access.isFolder ? access : access.effective(with: agentBinding.latest)
        self.client = client
        self.access = initial
        self.features = features
        self.agentBinding = agentBinding
        _targetModels = StateObject(wrappedValue: GuestTargetModels(target: initial.agentTarget))
        _memberName = State(initialValue: initial.agentName)
        _tab = tab
        self.gramUnread = gramUnread
        self.onOpenGram = onOpenGram
        self.onOpenVoiceSettings = onOpenVoiceSettings
        self.callProbes = callProbes
        self.onClose = onClose
    }

    /// Live share for SwiftUI body rendering (tracks both parent updates and live rebinds).
    /// For a folder share, the pane's one member (its terminal, under the name the host lists
    /// it by now) with live folder metadata (rename/deleted) from `SharedMachinesStore`.
    private var displayAccess: GuestAccess {
        if access.isFolder {
            let base = SharedMachinesStore.shared.access(id: access.id) ?? access
            return base.forFolderMember(GuestFolderMember(target: access.agentTarget, name: memberName))
        }
        return access.effective(with: agentBinding.current ?? agentBinding.latest)
    }

    /// Live share for long-running tasks (`pollLoop` / `refresh` / `send`) whose captured
    /// `self.access` predates a rebind or rename.
    private var currentAccess: GuestAccess {
        if access.isFolder { return displayAccess }
        return (SharedMachinesStore.shared.access(id: access.id) ?? access)
            .effective(with: agentBinding.latest)
    }

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// The shared agent's target-bound Chat and Topics models, replaced in place when the
    /// grant rebinds to a new `agentTarget` so unsent composer drafts, staged attachments,
    /// and active uploads stay alive across rebinds.
    @StateObject private var targetModels: GuestTargetModels
    private var chatModel: ChatModel { targetModels.chat }
    private var topicsModel: TopicsModel { targetModels.topics }
    /// The host serves `agent.transcript` to guests (its pong's `agent_transcript`).
    @State private var transcriptCapable = false
    /// The host serves `agy` transcripts to guests (its pong's `transcript_agy`).
    @State private var transcriptAgyCapable = false
    /// The host serves `claude` transcripts to guests (its pong's `transcript_claude`).
    @State private var transcriptClaudeCapable = false
    /// The host serves `codex` transcripts to guests (its pong's `transcript_codex`).
    @State private var transcriptCodexCapable = false
    /// The Chat tab's first appearance in this mount has set the tab from Settings' "omp
    /// agents open in"; after that the guest's own pick stands.
    @State private var chatDefaulted = false
    /// The host serves omp agents' topics (its pong's `agent_topics`).
    @State private var topicsCapable = false
    /// Device-wide preference: show every step, command and path in chat (default: simple view).
    @AppStorage(ChatPreference.showDetailsKey) private var showDetails = ChatPreference.defaultShowDetails
    @AppStorage(ChatPreference.foldAgentMessagesKey) private var foldAgentMessages = ChatPreference.defaultFoldAgentMessages
    /// The host advertises `guest_tools`: Chat tools panel (Preview, Terminal, Prompts, Files)
    /// and full transcript details (file links, subagent/review sheets, CI check detail/links,
    /// prompt history) for this granted agent.
    @State private var guestToolsAdvertised = false
    private var guestToolsCapable: Bool {
        guestToolsAdvertised && availability != .lost && availability != .removedFromFolder
            && targetModels.target == displayAccess.agentTarget
    }
    /// The Topics tab's first appearance in this mount has applied Settings' Topics default.
    @State private var topicsDefaulted = false
    /// The guest picked a tab themselves this mount: a default that arrives later (Chat or
    /// Topics found after a slow capability or discovery answer) never overrides it (#759).
    @State private var tabChosen = false

    /// Whether the shared agent can be reached right now.
    private enum Availability: Equatable {
        case connecting
        case running
        /// The agent isn't the pane's foreground program; the host refuses guests until it is.
        case paused
        /// Folder share: this agent was removed from the shared folder or the folder was deleted.
        case removedFromFolder
        case offline
        /// Revoked or otherwise gone for good.
        case lost
    }

    /// The host caps a prompt at 32 KiB (`invalid_params` beyond it).
    static let maxPromptBytes = 32 * 1024
    private static let pollNanoseconds: UInt64 = 5_000_000_000

    /// What the host calls this folder pane's member now; display only (the member is the
    /// terminal `access.agentTarget`).
    @State private var memberName: String
    @State private var folderRemovedReason: String?
    @State private var agent: AgentInfo?
    /// `agentBinding.revision` when `agent` was last listed, so a rebind/rename immediately
    /// invalidates stale cached agent metadata or name.
    @State private var agentBindingRevision: UInt64 = 0
    @State private var availability: Availability = .connecting
    @State private var streamGen = 0
    /// The composer's text. While the page draws, read only by the composer (`ComposerDraftText`).
    @State private var replyDraft = ComposerDraftText()
    private var reply: String {
        get { replyDraft.text }
        nonmutating set { replyDraft.text = newValue }
    }
    @State private var replyFocused = false
    @State private var dictating = false
    @State private var sending = false
    /// Counts Chat sends accepted here: each plays the Send press (`ChatSendPress`).
    @State private var sendPresses = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var note: String?
    /// Menu keys go out one after another, in the order they were tapped.
    @State private var menuKeyTask: Task<Void, Never>?
    /// Why the last status poll failed, when it wasn't a change of availability.
    @State private var connectionNote: String?
    @State private var attachments: [ComposerAttachment] = []
    @State private var sendingAttachmentID: UUID?
    @State private var failedAttachmentID: UUID?
    /// Uploads each staged file as it is added, so Send only posts and prompts. Released
    /// with the pane, which abandons the draft (cancels and discards its uploads).
    @State private var uploader = ComposerUploader()
    @State private var loadingAttachment = false
    @State private var showAttachSheet = false
    @State private var paneCovered = false
    @State private var showingPromptHistory = false
    @State private var paneWidth: CGFloat = 0
    @State private var topChromeHeight: CGFloat = 0
    private var tools: ChatTools { targetModels.tools }
    @AppStorage("ui.chatToolsWidth") private var preferredToolsWidth = Double(DesignTokens.Size.sidebarDefault)
    @GestureState private var resizingTools: CGFloat?
    @State private var toolsDividerHovered = false
    private static let toolsPanelInset: CGFloat = DesignTokens.Space.stackMedium
    private var toolsMemoryKey: ChatToolsAgentKey {
        ChatToolsAgentKey(machine: "guest:\(displayAccess.id)", paneID: displayAccess.agentTarget)
    }
    private var canDockTools: Bool {
        paneWidth >= DesignTokens.Size.sidebarMin + TopicsPane.minimumConversationWidth + Self.toolsPanelInset
    }
    private var toolsVisible: Bool { guestToolsCapable && showingChat && tools.panel.isOpen }
    private var toolsWidth: CGFloat? {
        guard toolsVisible, canDockTools, !tools.panel.isFullSize else { return nil }
        let remembered = tools.panel.width.map { CGFloat($0) } ?? CGFloat(preferredToolsWidth)
        return resizingTools ?? boundedToolsWidth(remembered)
    }
    private var phoneToolsSheetPresented: Bool {
        toolsVisible && !canDockTools && scenePhase.mountsChat
    }
    private var phoneToolsSheetBinding: Binding<Bool> {
        Binding(
            get: { phoneToolsSheetPresented },
            set: { presented in
                // A resize also dismisses the sheet, but the dock now owns the panel.
                if !presented, phoneToolsSheetPresented {
                    showTool(nil)
                }
            }
        )
    }
    private var phoneSheetDetentBinding: Binding<PresentationDetent> {
        Binding(
            get: { tools.panel.phoneDetent == .full ? .large : .medium },
            set: { detent in
                guard phoneToolsSheetPresented else { return }
                tools.panel.phoneDetent = detent == .large ? .full : .half
                saveSidePanelMemory()
            }
        )
    }
    private var dockedToolsTrailingInset: CGFloat {
        toolsWidth.map { $0 + Self.toolsPanelInset } ?? 0
    }
    private var toolsCoverChat: Bool { toolsVisible && toolsWidth == nil }
    private var isComposerCovered: Bool { paneCovered || showAttachSheet || showingPromptHistory || toolsCoverChat }
    private var promptHistoryAvailability: AgentPromptHistoryAvailability {
        .resolve(chatAvailable: showsChat, recoveryNeeded: chatRecoveryNeeded)
    }
    private var showsAgentPromptHistoryPresenter: Bool {
        guestToolsCapable && promptHistoryAvailability.keepsPresenter(showingTopicChat: showingTopics,
                                                                      isPresented: showingPromptHistory)
    }
    /// A FILE drag is hovering the terminal (#575), which drops into this composer.
    @State private var terminalDropTargeted = false
    @State private var findOpen = false
    @State private var findTerm = ""
    @State private var findGeneration = 0
    @State private var findDirection: FindRequest.Direction = .forward
    @State private var findMatches: (Int, Int, Bool) = (0, 0, false)
    @FocusState private var findFocused: Bool
    @StateObject private var composerKeyboard = ComposerKeyboard()
    /// The guest's own terminal text size (A− / A+), separate from the owner's setting.
    @AppStorage(GuestTerminalSize.storageKey) private var terminalFontSize = GuestTerminalSize.defaultPoints
    @AppStorage(ChatTextSize.storageKey) private var chatFontSize = ChatTextSize.defaultPoints
    /// The host refused guest resizing (an older host): for the rest of this session the
    /// terminal fits the agent's grid to the width and the size controls are gone.
    @State private var resizeRefused = false
    /// False while the guest has scrolled the terminal away from its newest output: the
    /// owner's jump button shows (`JumpToLatestButton`), and its tap bumps the token.
    @State private var terminalAtTail = true
    @State private var jumpToTailToken = 0
    /// What the terminal's top history capsule shows: loading, the load-earlier offer, or nothing.
    @State private var terminalHistoryPaging = TerminalHistoryPaging.hidden
    /// Bumped by the capsule's "Load earlier output" tap; the terminal pages once per bump.
    @State private var loadEarlierHistoryToken = 0
    /// The note row's height over the composer, and the terminal's: the composer floats over
    /// the terminal (as the owner's does), so only its resting row takes layout height.
    @State private var bottomChromeHeight: CGFloat = 0
    @State private var terminalHeight: CGFloat = 0
    @State private var wakePhase: AgentWakePhase = .awake
    @ObservedObject private var guestPush = GuestPushCenter.shared
    #if DEBUG
    @State private var forbiddenProbe = ""
    @State private var hostCallsProbe = ""
    @State private var streamOpensProbe = ""
    @State private var delayedDropCompletion: ((Data?, Error?) -> Void)?
    #endif

    /// The last listed `AgentInfo`, only while it still belongs to the current binding's
    /// target (never a stale row from a pre-rebind terminal).
    private var matchedAgent: AgentInfo? {
        guard let agent else { return nil }
        let current = displayAccess
        if current.isSharedAgent(agent) { return agent }
        if (agent.terminalID == nil || agent.terminalID?.isEmpty == true),
           agentBindingRevision == agentBinding.revision {
            return agent
        }
        return nil
    }

    /// The shared agent's current name: prefers the listed name only when fetched at the
    /// current binding revision for the current target, else the rebound share's `agentName`
    /// so a rebind/rename never pairs an old listed name with a new target.
    private var liveAgentName: String {
        let current = displayAccess
        if current.isFolder { return current.liveAgentName(listed: matchedAgent) }
        guard agentBindingRevision == agentBinding.revision else { return current.agentName }
        return current.liveAgentName(listed: matchedAgent)
    }

    /// The owner shares this agent's Gram with the guest (the host's hello says so), and a
    /// Gram inbox is there to open.
    private var showsGram: Bool { features.current?.gram == true && onOpenGram != nil }
    /// The Chat tab: a shared omp agent on a host with `agent_transcript`, or a shared agy,
    /// claude or codex agent on a host that also advertises its transcript capability, until
    /// the host says it cannot. A hibernated agent keeps Chat available across recoverable
    /// `transcript_unsupported` refusals so older servers degrade to the Sleeping state instead
    /// of dropping to Terminal and waking it.
    private var showsChat: Bool {
        ChatPreference.supportsChat(matchedAgent?.agent, transcriptCapable: transcriptCapable,
                                    agyCapable: transcriptAgyCapable,
                                    claudeCapable: transcriptClaudeCapable,
                                    codexCapable: transcriptCodexCapable)
            && (!chatModel.unsupported || (!wakePhase.isAwake && chatModel.unsupportedRecoverable))
    }
    /// A chat-capable shared agent whose transcript was refused (`transcript_unsupported`). A
    /// fresh omp/agy/claude/codex agent can be refused until its session file or conversation
    /// DB opens (#881); because hiding the Chat tab unmounts `ChatView`, recovery polling lives
    /// at pane scope so Chat reappears without closing and reopening the share.
    private var chatRecoveryNeeded: Bool {
        ChatPreference.needsRecovery(matchedAgent?.agent, transcriptCapable: transcriptCapable,
                                     agyCapable: transcriptAgyCapable,
                                     claudeCapable: transcriptClaudeCapable,
                                     codexCapable: transcriptCodexCapable,
                                     unsupported: chatModel.unsupportedRecoverable)
    }
    private var showingChat: Bool { showsChat && tab == .chat }
    /// The Topics tab: a shared omp agent on a host with `agent_topics` that answered its
    /// topic list this session, or whose session file already holds topics.
    private var showsTopics: Bool {
        topicsCapable && ChatPreference.isOmp(matchedAgent?.agent)
            && (topicsModel.offered || matchedAgent?.topicSessions?.contains { !$0.topicID.isEmpty } == true)
    }
    private var showingTopics: Bool { showsTopics && tab == .topics }
    /// The topic whose chat is actually mounted on screen, or nil when Topics is not showing
    /// or the selected topic is no longer in the list.
    private var visibleTopicChatID: String? {
        ReplyListenPolicy.visibleTopicID(
            showingTopics: showingTopics,
            resolvedTopicID: topicsModel.topic(topicsModel.selectedTopicID)?.id
        )
    }
    /// iPhone, a topic open: the topic is its own screen, with its own "‹ Topics" and
    /// "Terminal" header, so the guest page's header, status row and tab strip step aside.
    /// The status row comes back while the agent can't be reached: it says why the composer is off.
    private var topicFullScreen: Bool {
        sizeClass == .compact && showingTopics && topicsModel.topic(topicsModel.selectedTopicID) != nil
    }
    /// Neither Chat nor Topics covers the terminal.
    private var showingTerminal: Bool { !showingChat && !showingTopics }

    /// The page's ground: the terminal's, as the owner's pages.
    private var pageGround: Color { Palette.groundMachine }

    /// Typed here, not inline: a method-or-nil choice inside the long view chain is more than
    /// the compiler can resolve.
    private var guestOpenChatFile: (@MainActor (ChatFile) -> Void)? {
        guard guestToolsCapable else { return nil }
        return { file in openChatFileItem(file) }
    }
    private var guestChatFileSource: (@Sendable (ChatFile) -> (any ChatFileRangeSource)?)? {
        guard guestToolsCapable else { return nil }
        return chatFileSourceProvider
    }
    private var guestOpenPath: ((String) -> Void)? {
        guard guestToolsCapable else { return nil }
        return { path in openChatFile(path) }
    }

    private var chatLayer: some View {
        ChatView(client: client, model: chatModel,
                 viewer: .guest(name: access.guestName, ownerName: access.ownerName),
                 eventsPaneID: nil, isActive: true, live: availability == .running,
                 agentStatus: matchedAgent?.agentStatus,
                 wakePhase: wakePhase, onWake: wakeSleepingAgent,
                 agentKind: matchedAgent?.agent,
                 agentName: matchedAgent?.name ?? displayAccess.agentName,
                 ground: Palette.groundMachine,
                 onOpenTerminal: { tab = .terminal },
                 findRequest: findRequest,
                 onFindResult: { index, total, capped in findMatches = (index, total, capped) },
                 onOpenTopic: openStartedTopic,
                 onOpenFile: guestOpenPath,
                 guestTools: guestToolsCapable)
        // Typing redraws this page; the chat skips it (`ChatView ==`).
        .equatable()
        .environment(\.openChatFile, guestOpenChatFile)
        .environment(\.chatFileSourceProvider, guestChatFileSource)
        .modifier(FileRefusalAlert(tools: tools))
        .onAppear {
            topicsModel.connect(inboxChat: chatModel)
            // A started topic that ended before its first turn (gone from the
            // list: a guest has no events): back to the Inbox and its suggestion.
            topicsModel.onStartFailed = { _ in
                if tab == .topics { tab = showsChat ? .chat : .terminal }
            }
        }
        .id(displayAccess.agentTarget)
    }

    private func openStartedTopic(_ topicID: String) {
        Task {
            if await topicsModel.openStarted(topicID: topicID, client: client) {
                tab = .topics
            }
        }
    }

    private var topicsLayer: some View {
        TopicsPane(client: client, model: topicsModel,
                   viewer: .guest(name: access.guestName, ownerName: access.ownerName),
                   eventsPaneID: nil, isActive: true, live: availability == .running,
                   isHardwareCovered: isComposerCovered,
                   inboxPreview: matchedAgent?.activityText,
                   onOpenInbox: { tab = showsChat ? .chat : .terminal },
                   onOpenTerminal: { tab = .terminal },
                   onOpenVoiceSettings: onOpenVoiceSettings)
            .id(displayAccess.agentTarget)
            .padding(.bottom, -(bottomChromeHeight + ComposerStyle.restingHeight + 8))
    }

    private func pushPrompt(gram: Bool) -> some View {
        GuestPushPrompt(
            agentName: displayAccess.isFolder ? "folder \(displayAccess.displayTitle)" : displayAccess.agentName,
            ownerName: displayAccess.ownerName, gram: gram,
            onEnable: {
                Task { await guestPush.turnOn(displayAccess, client: client) }
            },
            onDecline: { guestPush.decline(displayAccess) })
        .padding(.horizontal, 12).padding(.bottom, 10)
        .transition(.opacity)
    }

    private var toolsOverlayInsets: EdgeInsets {
        EdgeInsets(top: DesignTokens.Space.stackTight,
                   leading: toolsWidth != nil ? 0 : Self.toolsPanelInset,
                   bottom: Self.toolsPanelInset, trailing: Self.toolsPanelInset)
    }

    private var toolsOverlay: some View {
        ZStack(alignment: .trailing) {
            if toolsVisible, canDockTools, scenePhase.mountsChat {
                chatToolsPanel
                    .frame(width: toolsWidth)
                    .overlay(alignment: .leading) {
                        if toolsWidth != nil { toolsDivider }
                    }
                    .padding(toolsOverlayInsets)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .clipped()
    }

    private var phoneToolsSheet: some View {
        chatToolsPanel
            .presentationDetents([.medium, .large], selection: phoneSheetDetentBinding)
            .presentationDragIndicator(.visible)
            .presentationBackground(Palette.ground)
            .presentationCornerRadius(DesignTokens.Radius.group)
    }

    // `page`, `connectedPage` and `body` are one modifier chain in three properties: as a single
    // expression it is too long for the compiler to type-check.
    private var page: some View {
        VStack(spacing: 0) {
            if !topicFullScreen {
                VStack(spacing: 0) {
                    header
                    statusRow
                    if showsGram || showsChat || showsTopics { tabStrip }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topChromeHeight = $0 }
            } else if centerMessage != nil {
                statusRow.padding(.top, 6).padding(.bottom, 8)
            }
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    // The terminal stays mounted under the Gram and Chat tabs, so its stream and
                    // scrollback survive a look at them (unless shown in the Chat tools Terminal tab).
                    if !(toolsVisible && tools.lastSelection == .terminal) {
                        terminalArea
                            .opacity(showingTerminal ? 1 : 0)
                            .allowsHitTesting(showingTerminal)
                            .accessibilityHidden(!showingTerminal)
                    }
                    // Not in the background (`ScenePhase.mountsChat`): the snapshots iOS takes
                    // there would lay the whole chat out again.
                    if showingChat, scenePhase.mountsChat {
                        chatLayer
                    }
                    // Topics brings its own composer (a topic's chat sends to that topic only), so
                    // it covers the page's composer too: drawn down over the bottom block, which
                    // keeps its height (so the terminal keeps its size) but hides.
                    if showingTopics, scenePhase.mountsChat {
                        topicsLayer
                    }
                    if guestPush.asking == displayAccess.id, let current = features.current {
                        pushPrompt(gram: current.gram)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { terminalHeight = $0 }
                // Under Topics the page's composer is not drawn, only its slot (so the terminal
                // keeps its size): a hidden text view there took the topic composer's touches.
                if showingTopics {
                    Color.clear.frame(height: bottomChromeHeight + ComposerStyle.restingHeight + 8)
                } else {
                    bottomBlock
                }
            }
            .allowsHitTesting(!toolsCoverChat)
            .accessibilityHidden(toolsCoverChat)
        }
        .countsPageRenders()
        .padding(.trailing, dockedToolsTrailingInset)
        .opacity(canDockTools && toolsCoverChat ? 0 : 1)
        .overlay { toolsOverlay }
        .sheet(isPresented: phoneToolsSheetBinding) { phoneToolsSheet }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            let wasDockable = canDockTools
            paneWidth = width
            if wasDockable != canDockTools, toolsVisible {
                tools.transferSearchFocus()
            }
        }
        .onChange(of: toolsCoverChat) { _, covered in
            if covered { replyFocused = false }
        }
        .background(pageGround.ignoresSafeArea())
        .overlay { EdgeSwipeBack { onClose() } }
    }

    private var connectedPage: some View {
        page
        // On the page, not the chat, which unmounts in the background (`chatSheets`).
        .chatSheets(client: client, model: chatModel,
                    viewer: .guest(name: access.guestName, ownerName: access.ownerName),
                    presents: showingChat, guestTools: guestToolsCapable, onOpenTerminal: { tab = .terminal })
        .onPreferenceChange(ChatCoveredKey.self) { paneCovered = $0 }
        .task { await pollLoop() }
        // Once the host's features are known: register for push (or explain it, when iOS
        // hasn't asked yet).
        .task(id: features.current) {
            guard let current = features.current else { return }
            await guestPush.connected(access, client: client, features: current)
        }
        // The Chat tab exists only where the host serves guests `agent.transcript`, the Topics
        // tab only where it serves `agent_topics`.
        .task(id: access.id) {
            let capabilities = try? await client.serverCapabilities()
            transcriptCapable = capabilities?.agentTranscript ?? false
            transcriptAgyCapable = capabilities?.transcriptAgy ?? false
            transcriptClaudeCapable = capabilities?.transcriptClaude ?? false
            transcriptCodexCapable = capabilities?.transcriptCodex ?? false
            topicsCapable = capabilities?.agentTopics ?? false
            guestToolsAdvertised = capabilities?.guestTools ?? false
        }
        // Whether the shared omp agent offers topics (#758), on `TopicsDiscoveryBackoff`'s
        // schedule (`topics_unsupported` stops; `topics_unreachable` backs off 60 s to 10 min).
        // A guest has no event stream: the task restarts, so the schedule starts over, when the
        // share comes back running after a pause, a reconnect or the host going offline, and
        // when the agent's status changes. `TopicsFollow` then polls the list every 15 s.
        .task(id: [displayAccess.agentTarget, topicsCapable ? "topics" : "",
                   ChatPreference.isOmp(matchedAgent?.agent) ? "omp" : "",
                   availability == .running ? "running" : "", matchedAgent?.agentStatus ?? "",
                   (matchedAgent?.topicSessions ?? []).map(\.topicID).joined(separator: ",")]) {
            guard topicsCapable, ChatPreference.isOmp(matchedAgent?.agent), availability == .running,
                  !topicsModel.offered else { return }
            await topicsModel.discover(client: client)
        }
        .modifier(TopicsFollow(client: client, model: topicsModel, eventsPaneID: nil,
                               showsInboxChat: showingChat && availability == .running && scenePhase.mountsChat,
                               showsTopics: showingTopics && availability == .running && scenePhase.mountsChat))
        // The session file's topics fill the list until the agent's first list answers, so a
        // busy or slow agent never leaves Topics with only the Inbox.
        .onChange(of: matchedAgent, initial: true) { _, next in
            if let next {
                wakePhase = wakePhase.applying(info: next)
            } else {
                wakePhase = .awake
            }
        }
        .onChange(of: wakePhase.isAwake) { wasAwake, isAwake in
            if !wasAwake && isAwake {
                Task { await chatModel.refresh(client: client) }
            }
        }
        .onChange(of: chatModel.askSettledRevision) { _, _ in
            Task { await refresh() }
        }
        .onChange(of: matchedAgent?.topicSessions ?? [], initial: true) { _, sessions in
            topicsModel.seed(sessions: sessions)
        }
        // When the shared agent rebinds to a new terminal target, reset only target-bound
        // Chat/Topics/terminal state and refresh, leaving unsent drafts and attachments intact.
        .onChange(of: displayAccess.agentTarget) { _, nextTarget in
            rebindTargetModels(to: nextTarget)
        }
        // Clear any cached `AgentInfo` from a previous terminal immediately when a returning
        // handshake rebinds or renames the grant, and refresh against the new binding.
        .onChange(of: agentBinding.current) { old, binding in
            guard let binding else { return }
            let current = currentAccess
            if let existing = agent, !current.isSharedAgent(existing) {
                agent = nil
            }
            if !rebindTargetModels(to: current.agentTarget),
               old?.target == binding.target, agent == nil {
                Task { await refresh() }
            }
        }
        // While the host refuses this chat-capable agent a transcript (`transcript_unsupported`),
        // ask again at pane scope: soon after it starts, then less often, and immediately when
        // the share returns to running, returns to the foreground, or the agent's status changes
        // (#881). A success clears `chatModel.unsupported`, which re-shows Chat and ends the loop.
        .task(id: [displayAccess.agentTarget, chatRecoveryNeeded ? "retry" : "",
                   availability == .running ? "running" : "",
                   scenePhase.mountsChat ? "active" : "", matchedAgent?.agentStatus ?? ""]) {
            guard chatRecoveryNeeded, availability == .running, scenePhase.mountsChat else { return }
            await chatModel.refresh(client: client)
            var attempt = 0
            while chatModel.unsupportedRecoverable, !Task.isCancelled {
                let delays = ChatPreference.recoveryDelays
                let seconds = delays[min(attempt, delays.count - 1)]
                attempt += 1
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                guard !Task.isCancelled else { return }
                await chatModel.refresh(client: client)
            }
        }
        // A shared chat-capable agent opens where Settings' "Agents open in" says (#735), once
        // per mount, as the owner's page opens from it; afterwards the guest's own pick stands. If
        // a temporary refusal hid Chat before the guest picked a tab, re-resolve the default on
        // recovery so Topics stays selected when it became available during the refusal (#881).
        .onChange(of: showsChat, initial: true) { _, available in
            if available, !chatDefaulted {
                chatDefaulted = true
                if !tabChosen {
                    switch ChatPreference.resolved(ChatPreference.settingMode, chatAvailable: true,
                                                   topicsAvailable: showsTopics) {
                    case .topics: tab = .topics
                    case .chat: tab = .chat
                    case .terminal: tab = .terminal
                    }
                }
            } else if !available, tab == .chat {
                if chatRecoveryNeeded, !tabChosen { chatDefaulted = false }
                tab = .terminal
            }
        }
        // Settings' "Agents open in" Topics opens the Topics tab once it exists, once per
        // mount, like Chat above, unless the guest already picked a tab; without topics that
        // setting opens Chat.
        .onChange(of: showsTopics) { _, available in
            if available, !topicsDefaulted {
                topicsDefaulted = true
                if ChatPreference.settingMode == .topics, !tabChosen { tab = .topics }
            } else if !available, tab == .topics {
                tab = showsChat ? .chat : .terminal
            }
        }
    }

    var body: some View {
        connectedPage
        .onChange(of: tab, initial: true) { _, newTab in
            if findOpen { toggleFind() }
            if newTab != .chat {
                tools.selection = nil
                ReplyListener.shared.handleChatHidden()
            } else {
                restoreToolsIfNeeded()
            }
        }
        // Leaving, switching, or losing the open topic from a refreshed list stops a hidden
        // Listen without relying on `TopicChat.onDisappear`, which also fires on backgrounding (#1404).
        .onChange(of: visibleTopicChatID) { old, next in
            if ReplyListenPolicy.shouldStopWhenVisibleTopicChanges(from: old, to: next) {
                ReplyListener.shared.handleChatHidden()
            }
        }
        .onChange(of: guestToolsAdvertised) { _, advertised in
            if advertised {
                restoreToolsIfNeeded()
            } else {
                discardGuestTools()
            }
        }
        .onChange(of: canDockTools) { _, dockable in
            if dockable {
                restoreToolsIfNeeded()
            }
        }
        .composerAttachPicker(
            isPresented: $showAttachSheet, loading: $loadingAttachment,
            room: { ComposerStaging.maxAttachments - attachments.count }
        ) { outcome in addPicked(outcome) }
        // Leaving the pane stops its uploads (a send waiting on one keeps it); closing it
        // for good releases the uploader, which cancels and discards them.
        .onDisappear {
            if toolsCoverChat { tools.selection = nil }
            uploader.pause()
            ReplyListener.shared.handleChatHidden()
        }
        .onAppear { uploader.resume() }
        #if DEBUG
        .overlay(alignment: .topLeading) { debugProbes }
        #endif
    }

    // MARK: - Chat tools

    private func boundedToolsWidth(_ width: CGFloat) -> CGFloat {
        min(max(DesignTokens.Size.sidebarMin, width.rounded()),
            paneWidth - TopicsPane.minimumConversationWidth - Self.toolsPanelInset)
    }

    private var toolsDivider: some View {
        let remembered = tools.panel.width.map { CGFloat($0) } ?? CGFloat(preferredToolsWidth)
        let start = boundedToolsWidth(remembered)
        let onMac = ProcessInfo.processInfo.isiOSAppOnMac
        let hitWidth = onMac ? DesignTokens.Space.stackSmall : DesignTokens.Size.topBarRow / 2
        let reset = {
            let def = Double(DesignTokens.Size.sidebarDefault)
            preferredToolsWidth = def
            tools.panel.width = def
            saveSidePanelMemory()
        }
        return Capsule()
            .fill(toolsDividerHovered || resizingTools != nil ? Palette.textDim : Palette.hairline)
            .frame(width: DesignTokens.Size.focusRing, height: DesignTokens.Size.topBarRow)
            .frame(width: hitWidth, alignment: .center)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .background { if !onMac { ColumnResizePointer() } }
            .onHover { toolsDividerHovered = $0 }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .updating($resizingTools) { drag, width, _ in
                        width = boundedToolsWidth(start - drag.translation.width)
                    }
                    .onEnded { drag in
                        let finalWidth = Double(boundedToolsWidth(start - drag.translation.width))
                        preferredToolsWidth = finalWidth
                        tools.panel.width = finalWidth
                        saveSidePanelMemory()
                    }
            )
            .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
            .padding(.vertical, DesignTokens.Size.topBar)
            .offset(x: -hitWidth / 2)
            .accessibilityElement()
            .accessibilityIdentifier("chat-tools-resize")
            .accessibilityLabel("Resize chat tools")
            .accessibilityValue("\(Int(resizingTools ?? start)) points")
            .accessibilityAdjustableAction { direction in
                let finalWidth = Double(boundedToolsWidth(start + (direction == .increment ? 10 : -10)))
                preferredToolsWidth = finalWidth
                tools.panel.width = finalWidth
                saveSidePanelMemory()
            }
            .accessibilityAction { reset() }
    }

    private func discardGuestTools() {
        targetModels.discardTools()
        ChatToolsMemory.store.remove(toolsMemoryKey)
        SidePanelMemory.remove(toolsMemoryKey)
    }

    private func saveSidePanelMemory() {
        guard guestToolsCapable else { return }
        SidePanelMemory.save(tools.panel, for: toolsMemoryKey)
    }

    private func toggleSidePanel() {
        guard guestToolsCapable else { return }
        if toolsVisible {
            showTool(nil)
            return
        }
        if findOpen { toggleFind() }
        replyFocused = false
        withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) {
            tools.panel.reopenPanel()
        }
        ChatToolsMemory.store.setUserTab(tools.selection, for: toolsMemoryKey)
        saveSidePanelMemory()
    }

    private func togglePanelFullSize() {
        if canDockTools {
            withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) {
                tools.panel.isFullSize.toggle()
            }
        } else {
            tools.panel.phoneDetent = tools.panel.phoneDetent == .full ? .half : .full
        }
        saveSidePanelMemory()
    }

    private func showTool(_ tool: ChatTool?) {
        guard guestToolsCapable else { return }
        if findOpen { toggleFind() }
        if tool != nil { replyFocused = false }
        ChatToolsMemory.store.setUserTab(tool, for: toolsMemoryKey)
        if tools.panel.isOpen != (tool != nil) {
            withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) { tools.selection = tool }
        } else {
            tools.selection = tool
        }
        saveSidePanelMemory()
    }

    private func dismissCoveringTools() {
        withAnimation(AppMotion.sidebar(reduceMotion: reduceMotion)) { tools.panel.closePanel() }
        saveSidePanelMemory()
    }

    private func restoreToolsIfNeeded() {
        guard guestToolsCapable, tab == .chat else { return }
        let plan = ChatToolsMemory.store.restore(
            for: toolsMemoryKey,
            canDockSideBySide: canDockTools,
            hasPreviewContent: tools.hasPreviewContent
        )
        if let lastTab = plan.lastTab, !tools.panel.isOpen {
            tools.restoreLastSelection(lastTab)
        }
        if !tools.panel.isOpen {
            let restored = SidePanelMemory.store.restore(for: toolsMemoryKey, canDockSideBySide: canDockTools)
            if !restored.state.tabs.isEmpty || restored.state.width != nil || restored.shouldShow {
                tools.panel = restored.state
            } else if let visibleTab = plan.visibleTab {
                tools.selection = visibleTab
            }
        }
    }

    private func openChatFile(_ path: String) {
        guard guestToolsCapable, !tools.refuses(path, cwd: matchedAgent?.cwd) else { return }
        if showingTopics { tab = .chat }
        showTool(.preview)
        tools.open(path, agent: matchedAgent, client: client, isGuest: true)
    }

    private func openChatFileItem(_ file: ChatFile) {
        guard guestToolsCapable else { return }
        if showingTopics { tab = .chat }
        tools.openChatFile(file)
        saveSidePanelMemory()
    }

    private var chatFileSourceProvider: @Sendable (ChatFile) -> (any ChatFileRangeSource)? {
        let client = self.client
        let agent = self.matchedAgent
        return { _ in
            guard let agent else { return nil }
            return HerdrClientChatFileSource(client: client, agent: agent)
        }
    }

    private var chatToolsPanel: some View {
        ChatToolsPanel(tools: tools, model: chatModel, client: client, agent: matchedAgent,
                       paneID: displayAccess.agentTarget, hostID: "guest:\(displayAccess.id)",
                       isDocked: toolsWidth != nil,
                       isFullSize: canDockTools ? tools.panel.isFullSize : tools.panel.phoneDetent == .full,
                       isPlaybackAllowed: toolsVisible && !dictating,
                       isGuest: true,
                       onToggleFullSize: togglePanelFullSize,
                       onSaveMemory: saveSidePanelMemory,
                       onSendComment: { [panel = tools] text, commentAttachments in
            guard panel === tools, toolsVisible, targetModels.target == currentAccess.agentTarget,
                  canAttach, !dictating else { return false }
            if toolsCoverChat { dismissCoveringTools() }
            var omittedPictures = false
            if !commentAttachments.isEmpty {
                if canAttach {
                    var stagedFiles: [ComposerAttachment] = []
                    for att in commentAttachments {
                        if let staged = GramStaging.stageData(att.pngData, named: att.name, in: ComposerStaging.session, maxBytes: ComposerStaging.maxFileBytes) {
                            stagedFiles.append(ComposerAttachment(name: att.name, mime: "image/png", isImage: true, staged: staged))
                        }
                    }
                    let remaining = max(0, ComposerStaging.maxAttachments - attachments.count)
                    let accepted = Array(stagedFiles.prefix(remaining))
                    if !accepted.isEmpty {
                        attachments.append(contentsOf: accepted)
                        uploader.start(accepted, client: client, into: $attachments)
                    }
                    if accepted.count < commentAttachments.count {
                        omittedPictures = true
                    }
                } else {
                    omittedPictures = true
                }
            }
            if omittedPictures {
                note = commentAttachments.count == 1
                    ? "The comment picture is not included; only the text was added."
                    : "Some comment pictures are not included; the comment text was added."
            }
            reply = reply.isEmpty ? text : reply + "\n\n" + text
            replyFocused = true
            return true
        },
                       select: showTool,
                       jump: { id in
            guard promptHistoryAvailability.permitsSelection else { return }
            if toolsCoverChat { dismissCoveringTools() }
            if findOpen { toggleFind() }
            chatModel.requestPromptJump(turnID: id)
        }, reuse: { text in
            if toolsCoverChat { dismissCoveringTools() }
            reply = reply.isEmpty ? text : reply + "\n" + text
            replyFocused = true
        }) {
            terminalArea
        }
        .id(ObjectIdentifier(tools))
    }

    // MARK: - Tabs

    /// Chat · Terminal, and Gram where the owner shares it: Gram opens the guest's Gram tab
    /// on this agent's own feed (#697). On iPad (regular width) a compact centred capsule
    /// with fixed-width tabs, not a strip across the whole page.
    private var tabStrip: some View {
        let compact = sizeClass == .regular
        let capsule = HStack(spacing: 4) {
            if showsTopics {
                tabButton("Topics", systemImage: "list.bullet", tab: .topics, id: "guest-tab-topics", compact: compact)
            }
            if showsChat {
                tabButton("Chat", systemImage: "bubble.left", tab: .chat, id: "guest-tab-chat", compact: compact)
            }
            tabButton("Terminal", systemImage: "terminal", tab: .terminal, id: "guest-tab-terminal", compact: compact)
            if showsGram, let onOpenGram {
                tabButton("Gram", systemImage: "paperplane", tab: nil, id: "guest-tab-gram",
                          badge: gramUnread, compact: compact, action: onOpenGram)
            }
        }
        .padding(3)
        .background(Capsule().fill(Palette.surface))
        .overlay(Capsule().stroke(Palette.hairlineQuiet, lineWidth: 1))
        .fixedSize(horizontal: compact, vertical: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("guest-tab-strip")

        return HStack(spacing: DesignTokens.Space.stackMedium) {
            capsule
            if guestToolsCapable && showingChat {
                Button { toggleSidePanel() } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: DesignTokens.Size.icon, weight: .medium))
                        .foregroundStyle(toolsVisible ? Palette.brand : Palette.text)
                        .frame(width: DesignTokens.Size.topBarRow, height: DesignTokens.Size.control)
                        .gramGlass(Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(PaneHeaderCirclePressStyle())
                .accessibilityLabel(toolsVisible ? "Hide chat tools" : "Show chat tools")
                .accessibilityIdentifier("chat-tools-toggle")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
    }

    /// One tab of the compact (iPad) strip: three of them fill the mockup's 450 pt capsule.
    private static let compactTabWidth: CGFloat = 145

    /// `tab` nil is a link out (Gram): never selected, `action` runs instead.
    private func tabButton(_ title: String, systemImage: String, tab value: GuestPaneTab?, id: String,
                           badge: Int = 0, compact: Bool = false, action: (() -> Void)? = nil) -> some View {
        let selected = value != nil && tab == value
        return Button {
            if let value {
                tabChosen = true
                tab = value
            } else {
                action?()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: systemImage).font(.system(size: 12, weight: .semibold))
                Text(title).font(Typography.app(14, .semibold))
                if badge > 0 {
                    Text("\(badge)")
                        .font(Typography.machine(11, .bold)).foregroundStyle(Palette.ground)
                        .padding(.horizontal, 6).frame(minWidth: 18, minHeight: 18)
                        .background(Capsule().fill(Palette.waiting))
                        .accessibilityIdentifier("guest-gram-unread")
                }
            }
            .foregroundStyle(selected ? Palette.text : Palette.textDim)
            .frame(maxWidth: compact ? nil : .infinity, minHeight: 34)
            .frame(width: compact ? Self.compactTabWidth : nil)
            .background(Capsule().fill(selected ? Palette.surfaceRaised : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge > 0 ? "\(title), \(badge) unread" : title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    // MARK: - Header

    private var heading: String {
        var parts = [liveAgentName]
        if let kind = matchedAgent?.agent, !kind.isEmpty, !parts.contains(kind) { parts.append(kind) }
        if let folder = matchedAgent?.guestFolder { parts.append(folder) }
        return parts.joined(separator: " · ")
    }

    /// The owner's agent header (#358): the round back button, the title (or the find
    /// field), and one capsule holding Find, Reconnect and ⋯ on the Terminal tab, ⋯ alone
    /// on Gram. No Share or Close: only the owner can invite people or close the agent.
    private var header: some View {
        HStack(spacing: 10) {
            PaneHeaderBackButton(identifier: "guest-back") { onClose() }
            if findOpen {
                InlineSearchField(
                    placeholder: "Find", text: $findTerm, focus: $findFocused,
                    matches: (index: findMatches.0, total: findMatches.1, capped: findMatches.2),
                    onNext: { stepFind(.forward) }, onPrevious: { stepFind(.backward) },
                    identifierPrefix: "guest-find")
                    .transition(AppMotion.opacityTransition)
            } else {
                Text(heading).font(Typography.app(16, .semibold))
                    .foregroundStyle(Palette.text).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(AppMotion.opacityTransition)
            }
            PaneHeaderCapsule {
                if !showingTopics {
                    InlineSearchToggle(isOpen: findOpen, identifier: "guest-find",
                                       target: CGSize(width: 40, height: 44)) { toggleFind() }
                }
                if showsAgentPromptHistoryPresenter {
                    AgentPromptHistoryToolbarButton(
                        chatModel: chatModel,
                        client: client,
                        agentTitle: liveAgentName,
                        availability: promptHistoryAvailability,
                        inSectionBar: false,
                        identifier: "pane-prompt-log-button",
                        isPresented: $showingPromptHistory
                    ) { turnID in
                        guard promptHistoryAvailability.permitsSelection else { return }
                        if findOpen { toggleFind() }
                        if toolsCoverChat { dismissCoveringTools() }
                        if !showingChat { tab = .chat }
                        chatModel.requestPromptJump(turnID: turnID)
                    }
                }
                PaneHeaderRefreshButton(identifier: "guest-refresh",
                                        refreshing: showingChat && chatModel.manualRefreshing) {
                    if showingChat {
                        Task { await chatModel.manualRefresh(client: client) }
                    } else if showingTopics {
                        Task {
                            await topicsModel.refresh(client: client)
                            if let topic = topicsModel.selectedTopicID {
                                await topicsModel.chatModel(for: topic).manualRefresh(client: client)
                            }
                        }
                    } else {
                        streamGen += 1
                        Task { await refresh() }
                    }
                }
                actionsMenu
            }
        }
        .frame(height: max(44, (44 * Typography.scale).rounded()))
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: findOpen)
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 8)
    }

    /// This share's push is off (or iOS refuses it): the ⋯ shows the owner's amber struck bell.
    private var notificationsOff: Bool {
        switch guestPush.status(for: access) {
        case .off, .denied: return true
        case .on, .unavailable, .failed: return false
        }
    }

    /// The owner's ⋯, trimmed to what a guest may do: copy the screen or the recent output
    /// (`agent.read`) and the guest's own text size on the Terminal tab, and this share's
    /// notifications (GuestPushCenter, as in Guest Settings) on every tab.
    private var actionsMenu: some View {
        Menu {
            if showingTerminal {
                TerminalCopyMenuSection(client: client, paneID: displayAccess.agentTarget)
            }
            // Chat size remains available even when the host cannot resize the terminal.
            if showingChat || (showingTerminal && !resizeRefused &&
                               (availability == .running || availability == .connecting)) {
                TerminalTextSizeMenuSection(
                    increaseID: "guest-font-increase", decreaseID: "guest-font-decrease",
                    onIncrease: {
                        if showingChat { chatFontSize = ChatTextSize.stepped(chatFontSize, by: 1) }
                        else { terminalFontSize = GuestTerminalSize.stepped(terminalFontSize, by: 1) }
                    },
                    onDecrease: {
                        if showingChat { chatFontSize = ChatTextSize.stepped(chatFontSize, by: -1) }
                        else { terminalFontSize = GuestTerminalSize.stepped(terminalFontSize, by: -1) }
                    },
                    onReset: {
                        if showingChat { chatFontSize = ChatTextSize.defaultPoints }
                        else { terminalFontSize = GuestTerminalSize.defaultPoints }
                    })
            }
            if showingChat {
                Button {
                    showDetails.toggle()
                } label: {
                    Label(showDetails ? "Hide details" : "Show details",
                          systemImage: showDetails ? "text.line.first.and.arrowtriangle.forward" : "list.bullet")
                }
                .accessibilityIdentifier("chat-toggle-details")
                Button {
                    foldAgentMessages.toggle()
                } label: {
                    Label(foldAgentMessages ? "Show agent messages in full" : "Fold agent messages",
                          systemImage: foldAgentMessages ? "bubble.left.and.bubble.right" : "text.bubble")
                }
                .accessibilityIdentifier("chat-toggle-fold-agent-messages")
            }
            if let action = guestPush.status(for: access).action {
                Button { runPushAction(action) } label: {
                    switch action {
                    case .turnOff: Label("Turn off notifications", systemImage: "bell.slash")
                    case .turnOn: Label("Turn on notifications", systemImage: "bell")
                    case .openSettings: Label("Allow notifications in Settings", systemImage: "gear")
                    case .retry: Label("Retry notifications", systemImage: "arrow.clockwise")
                    }
                }
                .accessibilityIdentifier("guest-notifications")
            }
        } label: {
            PaneActionsMenuLabel(notificationsOff: notificationsOff)
        }
        .accessibilityIdentifier("guest-actions")
        .accessibilityValue(notificationsOff ? "Notifications off" : "Notifications on")
    }

    private func runPushAction(_ action: GuestPushAction) {
        guard action != .openSettings else {
            guestPush.openSettings()
            return
        }
        Task { await guestPush.perform(action, access, client: client) }
    }

    /// The agent's status and "Shared by <owner>" under the header: the pill also carries
    /// CONNECTING / NOT RUNNING / OFFLINE / NEEDS <OWNER>, which the owner's title line has
    /// no room for beside the capsule.
    private var statusRow: some View {
        HStack(spacing: 8) {
            statusPill
            SharedByChip(owner: displayAccess.isFolder
                         ? "\(displayAccess.ownerName) · \(displayAccess.displayTitle)"
                         : displayAccess.ownerName)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var statusPill: some View {
        switch availability {
        case .connecting:
            GuestStatusPill(label: "CONNECTING", color: Palette.textDim, dot: .idle,
                            fill: Palette.surfaceRaised, working: false)
        case .paused, .removedFromFolder, .offline, .lost:
            let label = switch availability {
            case .offline: "OFFLINE"
            case .lost: "ACCESS REMOVED"
            case .removedFromFolder: "REMOVED"
            default: "NOT RUNNING"
            }
            GuestStatusPill(label: label,
                            color: Palette.textDim, dot: .idle, fill: Palette.surfaceRaised,
                            working: false)
        case .running:
            if !wakePhase.isAwake {
                switch wakePhase {
                case .sleeping(let since):
                    GuestStatusPill(label: AgentHibernation.guestPillLabel(sinceUnixMs: since),
                                    color: Palette.textDim, dot: .idle, fill: Palette.surfaceRaised,
                                    working: false)
                        .accessibilityIdentifier("pane-status-sleeping")
                case .waking:
                    GuestStatusPill(label: "WAKING…",
                                    color: Palette.textDim, dot: .working, fill: Palette.surfaceRaised,
                                    working: true)
                        .accessibilityIdentifier("pane-status-waking")
                case .wakeFailed:
                    GuestStatusPill(label: "WAKE FAILED",
                                    color: Palette.textDim, dot: .died, fill: Palette.surfaceRaised,
                                    working: false)
                        .accessibilityIdentifier("pane-status-wake-failed")
                case .awake:
                    EmptyView()
                }
            } else if waitingForOwner {
                GuestStatusPill(label: "NEEDS \(access.ownerName.uppercased())", color: Palette.waiting,
                                dot: .waiting, fill: Palette.waiting.opacity(0.14), working: false)
            } else {
                let group = matchedAgent.map { AgentRow(info: $0).group } ?? .working
                GuestStatusPill(label: group.sectionTitle, color: group.color, dot: GuestStatusPill.dot(for: group),
                                fill: group.color.opacity(0.13), working: group == .working)
            }
        }
    }

    /// The agent waits on a menu or question: the state in which the host lets a guest
    /// press the menu keys (`agent_status` blocked or `input_pending`).
    private var isBlocked: Bool {
        availability == .running && matchedAgent?.isAwaitingMenuInput == true
    }

    /// Blocked, and this guest's host keeps answers for the owner (an older host refused one).
    private var waitingForOwner: Bool { isBlocked && chatModel.answersRefused }

    /// The owner's menu keys, under the terminal, while the guest may answer.
    private var showsMenuKeys: Bool { isBlocked && !chatModel.answersRefused && showingTerminal }

    // MARK: - Terminal

    private var findRequest: FindRequest? {
        guard findOpen else { return nil }
        return FindRequest(term: findTerm, generation: findGeneration, direction: findDirection)
    }

    private var terminalArea: some View {
        ZStack(alignment: .top) {
            Palette.groundMachine
            // Unmounted while the host refuses the stream, and remounted fresh on recovery.
            // Also stays unmounted while a hibernated agent is viewed in Chat/Topics so
            // opening Chat does not attach the PTY and wake the pane.
            if (availability == .connecting || availability == .running),
               (showingTerminal || matchedAgent?.isHibernated != true) {
                LiveTerminalView(
                    client: client, paneID: displayAccess.agentTarget, viewOnly: true,
                    fitsStreamWidth: resizeRefused,
                    onResizeRefused: { resizeRefused = true },
                    onStreamEnded: streamEnded,
                    jumpToTailToken: jumpToTailToken,
                    onTailStateChange: { terminalAtTail = $0 },
                    onHistoryPagingChange: { terminalHistoryPaging = $0 },
                    loadEarlierHistoryToken: loadEarlierHistoryToken,
                    isAtTail: terminalAtTail,
                    fontSize: CGFloat(GuestTerminalSize.clamped(terminalFontSize)),
                    controlArmed: .constant(false),
                    findRequest: showingTerminal ? findRequest : nil,
                    onFindResult: { index, total in
                        if showingTerminal { findMatches = (index, total, false) }
                    },
                    // A file dropped anywhere on the terminal joins the composer, under the
                    // paperclip's own rule: only while the guest may attach (#575).
                    fileDrop: showingTerminal && canAttach ? TerminalFileDrop(
                        onTargetChange: { terminalDropTargeted = $0 },
                        onDrop: { acceptDroppedFiles($0) }) : nil)
                    .id("\(displayAccess.agentTarget)#\(streamGen)")
                    .accessibilityIdentifier("guest-terminal")
                    // The owner's terminal inset.
                    .padding(.horizontal, 8)
                    // The composer's drop highlight, around the whole terminal while a file
                    // drag hovers it; never hit-tests.
                    .overlay {
                        if terminalDropTargeted && showingTerminal {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.selection)
                                .strokeBorder(Palette.brand, lineWidth: 2)
                                .allowsHitTesting(false)
                                .accessibilityIdentifier("guest-terminal-drop-highlight")
                        }
                    }
                    // The owner's jump button while the guest reads history; a local scroll
                    // (view-only sends nothing).
                    .overlay(alignment: .bottom) {
                        ZStack {
                            if !terminalAtTail {
                                JumpToLatestButton(label: "Jump to latest output", identifier: "guest-latest",
                                                   regularGlass: true) { jumpToTailToken += 1 }
                                    .padding(.bottom, 16)
                                    .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
                            }
                        }
                        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: terminalAtTail)
                    }
                    .overlay(alignment: .top) {
                        ZStack {
                            TerminalHistoryCapsule(state: terminalHistoryPaging, identifierPrefix: "guest") {
                                loadEarlierHistoryToken += 1
                            }
                        }
                        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: terminalHistoryPaging)
                    }
            }
            if let message = centerMessage {
                GuestCenterMessage(icon: message.icon, title: message.title, detail: message.detail)
                    .padding(.horizontal, 24)
                    .padding(.top, 204)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var centerMessage: (icon: String, title: String, detail: String?)? {
        switch availability {
        case .paused:
            return ("pause.fill", "\(displayAccess.agentName) isn't running",
                    "Past messages and files stay in Chat.")
        case .removedFromFolder:
            let title = displayAccess.folderDeleted ? "Folder deleted" : "Removed from folder"
            let detail = folderRemovedReason
                ?? "\(displayAccess.agentName) is no longer in folder \(displayAccess.displayTitle). Go back to see the remaining agents."
            return ("folder.badge.minus", title, detail)
        case .offline:
            return ("wifi.slash", "\(displayAccess.machineLabel) is offline", nil)
        case .lost:
            return ("lock.fill", "Your access to \(displayAccess.isFolder ? "folder \(displayAccess.displayTitle)" : displayAccess.agentName) has ended",
                    "\(displayAccess.ownerName) removed your access. Ask \(displayAccess.ownerName) for a new invite to talk to \(displayAccess.isFolder ? "folder \(displayAccess.displayTitle)" : displayAccess.agentName) again.")
        case .connecting, .running:
            return nil
        }
    }

    // MARK: - Composer

    private var canCompose: Bool { availability == .running }
    /// When the composer takes an attachment: the paperclip's own enabled state, which a
    /// terminal drop shares.
    private var canAttach: Bool { canCompose && !sending && !loadingAttachment }

    private var hasContent: Bool {
        !attachments.isEmpty || !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The composer floats over the terminal, as the owner's does: only the note row and the
    /// composer's resting row take layout height, so a growing composer never resizes the
    /// agent's terminal.
    private var bottomBlock: some View {
        Color.clear
            .frame(height: bottomChromeHeight + ComposerStyle.restingHeight + 8)
            .overlay(alignment: .bottom) {
                VStack(spacing: 0) {
                    Group {
                        if !showingTerminal && note == nil && connectionNote == nil && !isBlocked {
                            Color.clear.frame(height: 4)
                        } else {
                            VStack(spacing: 0) {
                                noteRow.padding(.top, 2).padding(.bottom, showsMenuKeys ? 4 : 10)
                                if showsMenuKeys {
                                    GuestMenuKeyBar(enabled: canCompose, send: sendMenuKey)
                                        .padding(.bottom, 6)
                                }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomChromeHeight = $0 }
                    ComposerDraftScope {
                        ChatListenComposerSwap(
                            enabled: showingChat,
                            cardInsets: EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12),
                            onShow: { replyFocused = false },
                            onOpenVoiceSettings: onOpenVoiceSettings
                        ) {
                            composer
                        }
                    }
                        .environment(\.composerEditorRoom, terminalHeight)
                        // In Chat on iPad and Mac, the conversation column's width, centred under it.
                        .conversationColumn(showingChat)
                        .padding(.bottom, 8)
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(pageGround)
            }
    }

    /// The single line above the composer: an error note when there is one, else the
    /// question banner, else the view-only reminder.
    @ViewBuilder
    private var noteRow: some View {
        HStack(spacing: 7) {
            if let text = note ?? connectionNote {
                Text(text).foregroundStyle(Palette.textDim)
                    .accessibilityIdentifier("guest-note")
            } else if waitingForOwner {
                Image(systemName: "clock").font(.system(size: 12, weight: .semibold))
                Text("\(displayAccess.agentName) is asking a question only \(displayAccess.ownerName) can answer")
                    .accessibilityIdentifier("guest-blocked-banner")
            } else if isBlocked {
                Image(systemName: "questionmark.circle").font(.system(size: 12, weight: .semibold))
                Text(showingTerminal ? "\(displayAccess.agentName) is asking a question · answer with the keys below"
                                     : "\(displayAccess.agentName) is asking a question")
                    .accessibilityIdentifier("guest-question-banner")
            } else if availability == .running || availability == .connecting {
                Image(systemName: "eye").font(.system(size: 12, weight: .semibold))
                Text(resizeRefused ? "View-only · this host doesn't support guest resizing"
                                   : "Terminal is view-only · send messages below")
                    .accessibilityIdentifier("guest-view-only-note")
            }
        }
        .font(Typography.app(12, .medium))
        .foregroundStyle(isBlocked && note == nil && connectionNote == nil ? Palette.waiting : Palette.textFaint)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 26)
        .padding(.horizontal, 16)
    }

    private var placeholder: Text {
        switch availability {
        case .connecting: return Text("Connecting…")
        case .paused: return Text("Agent unavailable")
        case .removedFromFolder: return Text("Removed from folder")
        case .offline: return Text("Machine offline")
        case .lost: return Text("Access removed")
        case .running: break
        }
        let full = displayAccess.composerPlaceholder
        guard full.hasSuffix(displayAccess.guestName) else { return Text(full) }
        let lead = String(full.dropLast(displayAccess.guestName.count))
        return Text(lead) + Text(displayAccess.guestName).font(Typography.app(16, .medium)).foregroundColor(Palette.textDim)
    }

    private var composer: some View {
        AdaptiveComposer(
            text: reply,
            isFocused: replyFocused,
            hasAccessory: !attachments.isEmpty,
            // The standard reply bar's collapse button, while a software keyboard covers
            // the pane: the view-only terminal has nothing else to tap it away with.
            showsLeading: composerKeyboard.isVisible && !findFocused && replyFocused,
            isRecording: dictating
        ) { editorHeight in
            ComposerTextField(
                text: Bindable(replyDraft).text,
                isEnabled: canCompose && !dictating,
                isFocused: replyFocused,
                onFocusChange: { replyFocused = $0 },
                placeholder: "",
                accessibilityIdentifier: "guest-composer-input",
                capitalization: .sentences,
                autocorrection: .default,
                onChange: { _, _ in note = nil },
                onCommandReturn: { send() },
                onPasteFile: pasteAttachment,
                fixedHeight: editorHeight
            )
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay(alignment: .leading) {
                if reply.isEmpty && !dictating {
                    placeholder
                        .font(Typography.app(16))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }
            }
        } accessory: {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { attachmentChip($0) }
                    }
                    .padding(.horizontal, 7)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        } leading: {
            Button { replyFocused = false } label: {
                ComposerActionIcon(image: Image("ComposerKeyboard"))
            }
            .buttonStyle(ComposerIconButtonStyle())
            .accessibilityLabel("Collapse keyboard")
            .accessibilityIdentifier("guest-keyboard-button")
        } actions: {
            HStack(spacing: 4) {
                ComposerAttachButton(busy: loadingAttachment) { showAttachSheet = true }
                    .disabled(!canAttach)
                    .accessibilityIdentifier("guest-attach-button")
                MicButton(
                    text: Bindable(replyDraft).text,
                    isHardwareCovered: isComposerCovered,
                    recording: $dictating,
                    context: VoiceContext(activeAgent: liveAgentName),
                    voicePolicy: .guest
                )
                    .fixedSize()
                    .disabled(!canCompose || sending)
                    .accessibilityIdentifier("guest-mic-button")
                // One slot for Send and Saved Prompts, so the Send press survives the swap
                // the clearing composer makes in the same frame.
                ZStack {
                    if hasContent {
                        Button { send() } label: {
                            ComposerActionIcon(image: Image("ComposerSend"), primary: true, busy: sending,
                                               progress: uploader.sendProgress(attachments, sending: sending))
                        }
                        .buttonStyle(ComposerIconButtonStyle())
                        .disabled(!canCompose || sending || dictating || loadingAttachment)
                        .fixedSize()
                        .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                        .accessibilityLabel("Send message")
                        .accessibilityIdentifier("guest-send-button")
                    } else {
                        // The owner's saved prompts: a pick fills the composer and sends it as a
                        // message (`agent.prompt`), like a typed one.
                        SavedPromptsMenu { prompt in
                            reply = prompt.text
                            send()
                        }
                        .disabled(!canCompose || sending || dictating || loadingAttachment)
                        .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                        .accessibilityIdentifier("guest-saved-prompts")
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: hasContent)
                .modifier(ChatSendPress(trigger: sendPresses))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .opacity(canCompose ? 1 : 0.45)
        .disabled(!canCompose)
    }

    /// Staged picks or drops join the draft and start uploading at once, so Send only has
    /// to post them and prompt.
    private func addPicked(_ outcome: ComposerPickOutcome) {
        let picked = outcome.files.map {
            ComposerAttachment(name: $0.name, mime: $0.mime,
                               isImage: $0.mime.hasPrefix("image/"), staged: $0.staged)
        }
        attachments += picked
        uploader.start(picked, client: client, into: $attachments)
        note = outcome.note
    }

    /// Files dropped on the terminal (#575), staged by the composer's paste and drop rule
    /// (`PastedFile`) within the attachment cap, then added exactly as a paperclip pick.
    private func acceptDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        let files = TerminalFileDrop.files(in: providers)
        guard canAttach, !files.isEmpty else { return false }
        let room = ComposerStaging.maxAttachments - attachments.count
        let staging = PastedFile.stageAll(files, room: room)
        loadingAttachment = true
        Task { @MainActor in
            let outcome = await staging()
            loadingAttachment = false
            addPicked(outcome)
        }
        return true
    }

    /// Stages a pasted file into the guest composer using the same staging and upload path
    /// as the paperclip and terminal drop.
    @discardableResult
    private func pasteAttachment(_ provider: NSItemProvider) -> Bool {
        guard canAttach else { return false }
        guard attachments.count < ComposerStaging.maxAttachments else {
            note = "Up to \(ComposerStaging.maxAttachments) attachments at a time."
            return false
        }
        guard let type = PastedFile.stagingType(of: provider) else { return false }
        loadingAttachment = true
        Task { @MainActor in
            let staged = await PastedFile.stage(provider, as: type)
            loadingAttachment = false
            guard let attachment = staged.attachment else {
                note = staged.refusal ?? "Couldn't add that attachment."
                return
            }
            guard attachments.count < ComposerStaging.maxAttachments else {
                if let dir = attachment.staged?.dir {
                    try? FileManager.default.removeItem(at: dir)
                }
                note = "Up to \(ComposerStaging.maxAttachments) attachments at a time."
                return
            }
            attachments.append(attachment)
            uploader.start([attachment], client: client, into: $attachments)
            note = staged.refusal
        }
        return true
    }

    private func attachmentChip(_ file: ComposerAttachment) -> some View {
        let state = ComposerAttachmentState.for(
            file, upload: uploader.phase(of: file.id), sending: sending,
            sendingID: sendingAttachmentID, failedID: failedAttachmentID)
        // A file still uploading can go: removing it cancels its upload. Only a send in
        // flight holds the strip, so the batch it is delivering stays whole.
        return ComposerAttachmentChip(
            name: file.name, size: file.size, isImage: file.isImage,
            previewURL: file.staged?.url, state: state,
            canRemove: !sending,
            onRemove: { removeAttachment(file.id) },
            onRetry: { uploader.retry(file.id) }
        )
    }

    private func removeAttachment(_ id: UUID) {
        guard let current = attachments.first(where: { $0.id == id }) else { return }
        attachments.removeAll { $0.id == id }
        // Cancels a running upload, deletes the staged bytes, and discards a finished upload.
        uploader.remove(current)
    }

    // MARK: - Find

    private func toggleFind() {
        if findOpen {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                findOpen = false
                findTerm = ""
                findMatches = (0, 0, false)
            }
            findFocused = false
        } else {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                findOpen = true
            }
            findFocused = true
        }
    }

    private func stepFind(_ direction: FindRequest.Direction) {
        guard !findTerm.isEmpty else { return }
        findDirection = direction
        findGeneration += 1
    }

    // MARK: - Status

    private func pollLoop() async {
        while !Task.isCancelled, availability != .lost {
            await refresh()
            try? await Task.sleep(nanoseconds: Self.pollNanoseconds)
        }
    }

    /// Resets only target-bound Chat, Topics, and terminal paging/find state when the shared
    /// agent moves to a new `agentTarget`, keeping `reply`, `attachments`, and `uploader` live.
    @discardableResult
    private func rebindTargetModels(to nextTarget: String) -> Bool {
        guard targetModels.rebind(to: nextTarget) else { return false }
        if let existing = agent, !currentAccess.isSharedAgent(existing) {
            agent = nil
        }
        chatDefaulted = false
        topicsDefaulted = false
        if findOpen { toggleFind() }
        terminalAtTail = true
        terminalHistoryPaging = .hidden
        Task { await refresh() }
        return true
    }

    private func refresh() async {
        let baseAccess = access
        let shareID = access.id
        let bindingModel = agentBinding
        do {
            if baseAccess.isFolder {
                let listing = try await client.agentListing()
                if let folder = listing.folder {
                    SharedMachinesStore.shared.updateFolder(id: shareID, folder: folder)
                }
                let current = currentAccess
                if listing.folder?.deleted == true || current.folderDeleted {
                    agent = nil
                    folderRemovedReason = "\(current.ownerName) deleted the \(current.displayTitle) folder."
                    connectionNote = nil
                    setAvailability(.removedFromFolder)
                    return
                }
                // The pane's member is its terminal: a terminal now listed under this
                // member's name is another member, and never matches.
                if let matched = listing.agents.first(where: current.isSharedAgent) {
                    agent = matched
                    if let name = matched.name, !name.isEmpty { memberName = name }
                    folderRemovedReason = nil
                    connectionNote = nil
                    setAvailability(matched.guestRunning != false ? .running : .paused)
                } else {
                    agent = nil
                    folderRemovedReason = "\(memberName) is no longer in folder \(current.displayTitle)."
                    connectionNote = nil
                    setAvailability(.removedFromFolder)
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
            case .superseded(let current, _):
                if let existing = agent, !current.isSharedAgent(existing) {
                    agent = nil
                }
                return
            case .resolved(let current, let agents, let shared, let bindingRevision):
                guard agentBinding.revision == bindingRevision else {
                    if let existing = agent, !currentAccess.isSharedAgent(existing) {
                        agent = nil
                    }
                    return
                }
                if let shared {
                    agent = shared
                    agentBindingRevision = bindingRevision
                } else if let existing = agent, !current.isSharedAgent(existing) {
                    agent = nil
                }
                if let renamed = current.renamed(listing: agents) {
                    SharedMachinesStore.shared.update(renamed)
                    client.contentCache?.updateSharedAgent(target: renamed.agentTarget, name: renamed.agentName)
                    client.noteListedAgentRename(target: renamed.agentTarget, name: renamed.agentName)
                    agentBinding.noteListedRename(
                        target: renamed.agentTarget, name: renamed.agentName, at: bindingRevision)
                }
                connectionNote = nil
                // No agent, or one the host says isn't in the foreground: paused.
                if let shared, shared.guestRunning != false {
                    setAvailability(.running)
                } else {
                    setAvailability(.paused)
                }
            }
        } catch {
            let current = currentAccess
            // Anything but a change of availability (host busy, a dropped or refused
            // connection) is worth retrying: say so and keep polling.
            connectionNote = apply(error) ? nil
                : "Can't reach \(current.machineLabel) (\(GuestError.classify(error)?.description ?? error.localizedDescription)). Trying again…"
        }
    }

    private func setAvailability(_ next: Availability) {
        guard availability != .lost, next != availability else { return }
        let resuming = next == .running && availability != .connecting
        availability = next
        if next == .lost || next == .removedFromFolder { discardGuestTools() }
        if resuming { streamGen += 1 }
    }

    /// Maps a failed call or stream onto the screen; returns true when it was handled as a
    /// change of availability rather than a one-off failure. Only classifies: the caller
    /// decides whether to revalidate, so one refusal causes at most one roster refresh and a
    /// failed refresh never schedules another.
    @discardableResult
    private func apply(_ error: Error) -> Bool {
        guard let guest = GuestError.classify(error) else { return false }
        if guest.isAccessLost || guest == .revoked {
            setAvailability(.lost)
        } else if guest == .forbidden, currentAccess.isFolder {
            // Mid-session removal of this agent from the shared folder (or folder deletion):
            // drop the cached listing so the caller's revalidation asks the host.
            client.noteAgentListChanged()
        } else if guest == .paused {
            setAvailability(.paused)
        } else if guest == .hostOffline {
            setAvailability(.offline)
        } else {
            return false
        }
        return true
    }

    private func streamEnded(_ error: Error?) {
        guard let error, apply(error) else { return }
        Task { await refresh() }
    }

    // MARK: - Menu keys

    /// Presses one of the owner's menu keys in the shared agent's pane (`pane.send_keys`).
    /// The host takes these from a guest only while the agent waits on a menu, and only
    /// `GuestMenuKeyBar.keys`. A refused key says nothing about who may answer (herdrup#714):
    /// the menu may have closed, the host may still be settling the key before it, or it may
    /// not see this dialog as a menu. The keys stay, and a refusal while the agent still
    /// waits says the key was not taken; only the chat's explicit signals
    /// (`ChatModel.answersRefused`) hand the question to the owner.
    private func sendMenuKey(_ key: String) {
        guard GuestMenuKeyBar.keys.contains(key), let pane = matchedAgent?.paneID else { return }
        let previous = menuKeyTask
        menuKeyTask = Task {
            await previous?.value
            guard !Task.isCancelled, !chatModel.answersRefused else { return }
            do {
                try await client.sendPaneKeys(pane: pane, keys: [key])
                note = nil
            } catch is CancellationError {
                return
            } catch let error where GuestError.classify(error) == .forbidden {
                await refresh()
                if isBlocked { note = "That key wasn't taken. Try again in a moment." }
            } catch {
                note = failureNote(error)
            }
        }
    }

    // MARK: - Send

    private func wakeSleepingAgent() {
        let since = wakePhase.sinceUnixMs ?? matchedAgent?.hibernatedSinceUnixMs
        wakePhase = wakePhase.beginningWake(sinceUnixMs: since)
        let target = currentAccess.agentTarget
        Task {
            do {
                try await client.wakePane(paneID: target)
                await refresh()
                await chatModel.refresh(client: client)
            } catch {
                let message = (error as? APIError)?.message ?? error.localizedDescription
                wakePhase = wakePhase.failingWake(error: message, sinceUnixMs: since)
            }
        }
    }

    private func send() {
        guard canCompose, !sending, !dictating, !loadingAttachment, hasContent else { return }
        if wakePhase.isSleepingOrFailed {
            wakePhase = wakePhase.beginningWake(sinceUnixMs: matchedAgent?.hibernatedSinceUnixMs)
        }
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= Self.maxPromptBytes else {
            note = "Messages are limited to 32 KB. Send it in parts, or attach it as a file."
            return
        }
        sending = true
        note = nil
        // A folder pane's batch goes to its one member's terminal (`access.agentTarget`), for
        // every attachment post and the prompt, however long the uploads take.
        let batch = attachments
        let sendChatModel = chatModel
        // In Chat the bubble enters (and the chat follows it) on the send motion, and a
        // multi-line composer shrinks with it; both are staged now.
        let outgoingID = showingChat ? withAnimation(ChatSendMotion.bubble(reduceMotion: reduceMotion)) {
            sendChatModel.stageOutgoing(text: text, author: .guest(name: access.guestName), files: batch)
        } : nil
        if outgoingID != nil, ChatSendMotion.acceptSend(reduceMotion: reduceMotion) { sendPresses += 1 }
        let clearedReply = reply
        ChatSendMotion.clearComposer(inChat: outgoingID != nil) { reply = "" }
        // Leaving the app or locking the phone mid-upload suspends it, which drops the
        // relay connection and fails the send; this keeps it running for iOS's grace period.
        let background = BackgroundAssertion(name: "herdr.guest.send")
        Task {
            defer { sending = false; sendingAttachmentID = nil; background.end() }
            failedAttachmentID = nil
            var promptAttempted = false
            if let outgoingID, !(await sendChatModel.prepareOutgoing(outgoingID, client: client)) {
                if reply.isEmpty { reply = clearedReply }
                return
            }
            do {
                var prompt = text
                if !batch.isEmpty {
                    let delivered = try await deliver(batch)
                    prompt = GramAttachmentPrompt.text(text, delivered: delivered)
                }
                sendChatModel.updateOutgoing(outgoingID, state: .sending, wireText: prompt)
                promptAttempted = true
                let receipt = try await client.prompt(
                    pane: currentAccess.agentTarget, text: prompt,
                    waitUntil: HerdrClient.anyAgentStatus, timeoutMs: 6000)
                sendChatModel.updateOutgoing(outgoingID, state: receipt == .submitted ? .submitted : .unconfirmed)
                // Each file's staged bytes went when its gram posted (the sender), and each
                // post consumed its upload: nothing left on the host to discard.
                let sentIDs = Set(batch.map(\.id))
                attachments.removeAll { sentIDs.contains($0.id) }
                uploader.forget(sentIDs)
                if reply.trimmingCharacters(in: .whitespacesAndNewlines) == text { reply = "" }
                // Attachments are the guest's own Grams: the Gram inbox reloads this host.
                if !batch.isEmpty, showsGram { PushCenter.shared.guestGramArrived(hostID: access.endpoint.hostID) }
            } catch {
                note = failureNote(error)
                let state: TranscriptSendState
                if !promptAttempted {
                    state = .notDelivered("Attachment upload did not complete.")
                } else if let api = error as? APIError {
                    state = TranscriptSendState(rejection: api)
                } else {
                    state = .unconfirmed
                }
                sendChatModel.updateOutgoing(outgoingID, state: state)
                if case .notDelivered = state {
                    if reply.isEmpty { reply = clearedReply }
                } else {
                    // An uncertain response must not leave a one-tap duplicate send.
                    let sentIDs = Set(batch.map(\.id))
                    attachments.removeAll { sentIDs.contains($0.id) }
                    uploader.forget(sentIDs)
                }
            }
            // The request returned: look for the prompt in the transcript now rather than
            // at the next poll (guests have no event stream).
            if outgoingID != nil, promptAttempted {
                let liveChatModel = chatModel
                Task {
                    await refresh()
                    await liveChatModel.refresh(client: client)
                }
            }
        }
    }

    /// Posts each staged file as a gram to the shared agent (`GramAttachmentSender`), or to a
    /// folder pane's member terminal (`GuestAccess.gramPostRecipient`), remembering each step
    /// so a retry after a failure resumes rather than re-sends. Each file has been uploading
    /// since it was added (`uploader`): the ones that landed post at once, the rest are
    /// awaited, and only one whose upload failed or the host lost uploads here.
    private func deliver(_ batch: [ComposerAttachment]) async throws -> [GramAttachmentPrompt.Delivered] {
        let sender = uploader.sender(client: client, into: $attachments, post: { _, attachment in
            let current = currentAccess
            let listed = agentBindingRevision == agentBinding.revision ? matchedAgent : nil
            let target = current.gramPostRecipient(listed: listed)
            return try await client.guestGramPost(
                text: "Attachment from \(current.guestName).", to: target,
                attachment: attachment
            ).id
        })
        let result = await sender.send(batch, sending: { sendingAttachmentID = $0.id }) { file in
            guard let index = attachments.firstIndex(where: { $0.id == file.id }) else { return }
            attachments[index] = file
        }
        switch result {
        case .success(let delivered):
            return delivered
        case .failure(let failure):
            failedAttachmentID = failure.attachment.id
            throw failure.error
        }
    }

    private func failureNote(_ error: Error) -> String {
        let current = currentAccess
        if let guest = GuestError.classify(error) {
            // A refused send in a folder share: revalidate membership once.
            if apply(error), guest == .forbidden, current.isFolder { Task { await refresh() } }
            switch guest {
            case .paused: return "\(current.agentName) isn't running, so it wasn't sent."
            case .revoked: return "\(current.ownerName) revoked your access."
            case .forbidden: return "\(current.ownerName)'s machine doesn't allow that."
            default: return guest.description
            }
        }
        if let api = error as? APIError, api.code == "invalid_params" {
            return "\(current.ownerName)'s machine refused the message: \(api.message)"
        }
        return "Couldn't send: \(error.localizedDescription)"
    }

    // MARK: - Debug probes

    #if DEBUG
    /// For the UI tests: methods the mock host refused as not allowed for guests
    /// (`guest-forbidden-calls`), and the Gram and push calls it answered, with their
    /// arguments (`guest-host-calls`).
    private var debugProbes: some View {
        ZStack {
            if callProbes {
                Color.clear
                    .accessibilityElement()
                    .accessibilityIdentifier("guest-forbidden-calls")
                    .accessibilityLabel(forbiddenProbe)
                Color.clear
                    .accessibilityElement()
                    .accessibilityIdentifier("guest-host-calls")
                    .accessibilityLabel(hostCallsProbe)
            }
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("guest-stream-opens")
                .accessibilityLabel(streamOpensProbe)
        }
        .frame(width: 1, height: 1)
        .overlay(alignment: .topLeading) {
            if UITestConfig.environment["HERDR_MOCK_DELAYED_DROP"] == "1" {
                HStack {
                    Button("Drop file") {
                        let provider = NSItemProvider()
                        provider.suggestedName = "delayed-report.pdf"
                        provider.registerDataRepresentation(
                            forTypeIdentifier: "com.adobe.pdf", visibility: .all
                        ) { completion in
                            Task { @MainActor in delayedDropCompletion = completion }
                            return nil
                        }
                        acceptDroppedFiles([provider])
                    }
                    .accessibilityIdentifier("guest-fixture-drop-file")
                    Button("Finish staging") {
                        let completion = delayedDropCompletion
                        delayedDropCompletion = nil
                        completion?(Data("%PDF-1.4 delayed drop\n".utf8), nil)
                    }
                    .disabled(delayedDropCompletion == nil)
                    .accessibilityIdentifier("guest-fixture-finish-staging")
                    Button("Send shortcut") { send() }
                        .accessibilityIdentifier("guest-fixture-send-shortcut")
                }
                .buttonStyle(.bordered)
                .fixedSize()
                .offset(x: 12, y: 80)
            }
        }
        .task {
            while !Task.isCancelled {
                forbiddenProbe = GuestMockTransport.forbiddenCalls.joined(separator: ",")
                hostCallsProbe = GuestMockTransport.hostCalls.joined(separator: ";")
                streamOpensProbe = "\(GuestMockTransport.streamOpens)"
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
    #endif
}

/// Owns the target-bound chat, topics and tools for `GuestPaneView`, replacing them
/// when the shared agent moves to a new `agentTarget` while keeping the pane's unsent draft,
/// staged attachments, and uploader alive.
@MainActor
final class GuestTargetModels: ObservableObject {
    private(set) var target: String
    @Published private(set) var tools = ChatTools()
    private(set) var chat: ChatModel
    private(set) var topics: TopicsModel
    private var topicsCancellable: AnyCancellable?

    init(target: String) {
        self.target = target
        self.chat = ChatModel(target: target)
        self.topics = TopicsModel(target: target)
        observeChildren()
    }

    func discardTools() {
        tools.cancelDownload()
        tools = ChatTools()
    }

    func rebind(to nextTarget: String) -> Bool {
        guard nextTarget != target else { return false }
        discardTools()
        target = nextTarget
        chat = ChatModel(target: nextTarget)
        topics = TopicsModel(target: nextTarget)
        observeChildren()
        return true
    }

    private func observeChildren() {
        topicsCancellable = topics.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}

extension AgentInfo {
    /// The folder a guest sees for this agent: the nearest cwd component that isn't just the
    /// agent's own name or kind ("~/repos/llm-opt" for llm-opt → "repos").
    var guestFolder: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        let skip = Set([name, agent].compactMap { $0 })
        return URL(fileURLWithPath: cwd).pathComponents.reversed()
            .first { $0 != "/" && $0 != "." && !skip.contains($0) }
    }
}

/// The status pill of the guest pane's status row: the activity spinner while the agent works (as
/// the owner's header, owner picks 2026-11-24 item 6), the status dot otherwise.
private struct GuestStatusPill: View {
    let label: String
    let color: Color
    let dot: StatusDot.Status
    let fill: Color
    let working: Bool

    /// A roster group's dot: amber for needs-you and unrecognised (as the group colours), red
    /// for stopped, faint for idle.
    static func dot(for group: AgentGroup) -> StatusDot.Status {
        switch group {
        case .needsYou, .unrecognised: return .waiting
        case .stopped: return .died
        case .working: return .working
        case .idle: return .idle
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            if working {
                ActivitySpinner()
            } else {
                StatusDot(dot)
            }
            Text(label).font(Typography.machine(12, .semibold)).tracking(1.2)
                .foregroundStyle(color)
        }
        .padding(.horizontal, 11)
        .frame(height: 26)
        .background(Capsule().fill(fill))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest-status-pill")
    }
}

/// "Shared by <owner>": whose agent the guest is looking at.
struct SharedByChip: View {
    let owner: String

    var body: some View {
        Text("Shared by \(owner)")
            .font(Typography.app(12, .medium))
            .foregroundStyle(Palette.textDim)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
    }
}

/// The card over the terminal when the agent can't be reached.
private struct GuestCenterMessage: View {
    let icon: String
    let title: String
    let detail: String?

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .frame(width: 46, height: 46)
                .background(Circle().fill(Palette.surfaceRaised))
                .padding(.bottom, 12)
            Text(title)
                .font(Typography.app(17, .semibold)).foregroundStyle(Palette.text)
                .padding(.bottom, detail == nil ? 0 : 6)
            if let detail {
                Text(detail)
                    .font(Typography.app(14)).foregroundStyle(Palette.textDim)
                    .lineSpacing(5)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22).padding(.horizontal, 20)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).strokeBorder(Palette.hairline, lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("guest-center-message")
    }
}

/// The owner's menu keys (the terminal's quick-key row: esc, space, arrows, tab and the
/// pinned Return), for a guest answering a plan approval, a permission prompt or a
/// multi-part question. Only keys a guest's host accepts, and nothing that types text.
struct GuestMenuKeyBar: View {
    /// Every key this bar sends; the host's guest gate allows exactly these and digits, y, n.
    static let keys: Set<String> = ["Escape", "Space", "Left", "Up", "Down", "Right", "Tab", "Enter"]

    let enabled: Bool
    let send: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    keyCap(label: "esc", key: "Escape")
                    keyCap(label: "space", key: "Space", minWidth: 84)
                    ComposerKeyGroup {
                        keyCap(image: "ComposerKeyLeft", key: "Left", grouped: true)
                        ComposerKeyDivider()
                        keyCap(image: "ComposerKeyUp", key: "Up", grouped: true)
                        ComposerKeyDivider()
                        keyCap(image: "ComposerKeyDown", key: "Down", grouped: true)
                        ComposerKeyDivider()
                        keyCap(image: "ComposerKeyRight", key: "Right", grouped: true)
                    }
                    keyCap(label: "tab", key: "Tab")
                }
                .padding(.leading, 16).padding(.trailing, 12).padding(.vertical, 4)
            }
            // Keys fade out just before the pinned Return instead of sliding under it.
            .mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                }
            )
            keyCap(image: "ComposerKeyEnter", key: "Enter", primary: true)
                .padding(.trailing, 16)
        }
        .disabled(!enabled)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("guest-menu-keys")
    }

    private func keyCap(label: String? = nil, image: String? = nil, key: String, primary: Bool = false,
                        grouped: Bool = false, minWidth: CGFloat = 44) -> some View {
        Button {
            AppHaptics.impact(.light)
            send(key)
        } label: {
            ComposerQuickKeyLabel(text: label ?? key, imageName: image, primary: primary,
                                  grouped: grouped, minWidth: minWidth)
        }
        .buttonStyle(ComposerQuickKeyButtonStyle())
        .accessibilityLabel(Text(key))
    }
}
