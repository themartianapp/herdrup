import os
import SwiftUI
import HerdrKit
import UniformTypeIdentifiers

private let chatToolsLog = Logger(subsystem: "herdrup", category: "chat-tools")

extension ChatTool {
    var icon: String {
        switch self {
        case .preview: "doc.richtext"
        case .terminal: "terminal"
        case .prompts: "clock.arrow.circlepath"
        case .files: "folder"
        }
    }
}

/// The tools panel state each agent had open, keyed by machine + pane, for this run of the app.
@MainActor enum ChatToolsMemory {
    static var store = ChatToolsMemoryStore()

    #if DEBUG
    static func resetForUITest() {
        store = ChatToolsMemoryStore()
    }
    #endif
}

/// Step 2 side panel state remembered per agent (tabs, active tab, width, sheet height),
/// persisted across app launches in UserDefaults (bounded, metadata only, no contents/tokens)
/// and cleared when a machine is removed.
@MainActor enum SidePanelMemory {
    private static let storageKey = "herdr.sidePanelMemory.v1"

    static var store: SidePanelMemoryStore = loadInitial() {
        didSet { InteractivePageKeeper.shared.prune() }
    }

    /// Whether the remembered panel of the page's agent has it open in a tab.
    static func hasPage(_ key: InteractivePageKeeper.Key) -> Bool {
        store.hasFileTab(key.path, for: key.agent)
    }

    private static func loadInitial() -> SidePanelMemoryStore {
        #if DEBUG
        if ScreenshotMock.mode != nil { return SidePanelMemoryStore() }
        #endif
        guard let data = UserDefaults.standard.data(forKey: storageKey) else {
            return SidePanelMemoryStore()
        }
        return SidePanelMemoryStore(snapshotData: data)
    }

    static func persist() {
        #if DEBUG
        if ScreenshotMock.mode != nil { return }
        #endif
        if let data = store.encodeSnapshot() {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    static func save(_ state: SidePanelState, for key: ChatToolsAgentKey) {
        store.save(state, for: key)
        persist()
    }

    static func prune(machine: String, livePaneIDs: Set<String>, keeping protectedPaneID: String? = nil) {
        let before = store.count
        store.prune(machine: machine, livePaneIDs: livePaneIDs, keeping: protectedPaneID)
        if store.count != before {
            persist()
        }
    }

    static func remove(_ key: ChatToolsAgentKey) {
        store.remove(key)
        persist()
    }

    static func removeMachine(hostKey: String) {
        store.removeMachine(exactOrPrefix: hostKey)
        persist()
    }

    static func removeGuestMachine(accessID: String) {
        store.removeMachine(exact: "guest:\(accessID)")
        persist()
    }

    #if DEBUG
    static func resetForUITest() {
        store = SidePanelMemoryStore()
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
    #endif
}

/// Says why a tapped file does not open.
struct FileRefusalAlert: ViewModifier {
    @Bindable var tools: ChatTools

    func body(content: Content) -> some View {
        content.alert("Can't open this file", isPresented: $tools.refusal.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(tools.refusal ?? "")
        }
    }
}

/// One per pane (owner or guest with `guest_tools`). Only explicit opens read from the
/// machine. Switching tabs, folding the phone and restoring the app never re-read a file.
@MainActor @Observable
final class ChatTools {
    /// Step 2 side panel state (single row of content-named tabs, start page, full size, width, detent).
    var panel = SidePanelState()
    /// Server-provided "Made in this chat" list when `agent_files` is advertised; `nil` uses transcript fallback.
    private(set) var serverFiles: [ChatFile]?
    /// Running local sites discovered for this agent pane via `site.list` / `site.list_changed`.
    private(set) var runningSites: [SiteInfo] = []
    private(set) var loadingFiles = false
    private(set) var filesRevision: UInt64 = 0
    /// Contextual controls reported by the active `ChatFileViewer` for the floating bottom bar.
    var viewerControls: [ViewerControl] = []
    /// Current shareable URL when the Step 4 Browser tab is active.
    var browserShareURL: URL?
    @ObservationIgnored private var fallbackFilesCache: (revision: Int, paneID: String, hostID: String, files: [ChatFile])?

    var selection: ChatTool? {
        get {
            guard panel.isOpen else { return nil }
            return panel.activeTab?.legacyTool ?? storedLastSelection
        }
        set {
            if let newValue {
                storedLastSelection = newValue
                panel.openTool(newValue)
            } else {
                panel.closePanel()
            }
        }
    }
    private var storedLastSelection: ChatTool = .files
    var lastSelection: ChatTool {
        panel.activeTab?.legacyTool ?? storedLastSelection
    }
    var hasPreviewContent: Bool { path != nil || inlineMedia != nil || panel.tabs.contains(where: { $0.file != nil }) }
    func restoreLastSelection(_ tab: ChatTool) {
        storedLastSelection = tab
    }

    /// Why the file last tapped does not open; `FileRefusalAlert` shows it until dismissed.
    var refusal: String?

    /// Whether `path` is never opened; the reason is then shown.
    func refuses(_ path: String, cwd: String?) -> Bool {
        refusal = ChatFile.refusal(for: path, cwd: cwd)
        return refusal != nil
    }

    func openChatFile(_ file: ChatFile, cwd: String? = nil) {
        guard !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: cwd) else { return }
        viewerControls = []
        storedLastSelection = .preview
        panel.openFile(file, cwd: cwd)
    }

    func fallbackFiles(from model: ChatModel, paneID: String, hostID: String, cwd: String = "") -> [ChatFile] {
        let rev = model.turnsRevision
        if let cached = fallbackFilesCache,
           cached.revision == rev,
           cached.paneID == paneID,
           cached.hostID == hostID {
            return cached.files
        }
        let extracted = ChatFile.extractFromTurns(
            model.turns,
            paneId: paneID,
            hostId: hostID,
            cwd: cwd
        ).filter { !ChatFile.isBlockedSecretOrHiddenPath($0.path, cwd: cwd.isEmpty ? nil : cwd) }
        fallbackFilesCache = (rev, paneID, hostID, extracted)
        return extracted
    }

    func refreshAgentFiles(client: HerdrClient, paneID: String, hostID: String, cwd: String? = nil) async {
        #if DEBUG
        if let fixture = SidePanelFixture.current {
            serverFiles = fixture.files.filter { !ChatFile.isBlockedSecretOrHiddenPath($0.path, cwd: cwd) }
            loadingFiles = false
            return
        }
        #endif
        guard await client.agentFilesCapable() else {
            serverFiles = nil
            return
        }
        loadingFiles = true
        defer { loadingFiles = false }
        if let page = try? await client.agentFiles(target: paneID) {
            serverFiles = page.files
                .map { ChatFile(item: $0, paneId: paneID, hostId: hostID) }
                .filter { !ChatFile.isBlockedSecretOrHiddenPath($0.path, cwd: cwd) }
            filesRevision = page.revision
        }
    }

    func refreshRunningSites(client: HerdrClient, paneID: String, machineID: String?) async {
        #if DEBUG
        if SidePanelFixture.current != nil {
            runningSites = []
            return
        }
        #endif
        guard !paneID.isEmpty,
              SiteProxyAccess.canUseBrowser(
                siteProxyCapable: await client.siteProxyCapable(),
                paneID: paneID,
                machineID: machineID
              )
        else {
            runningSites = []
            return
        }
        if let result = try? await client.siteList(target: paneID) {
            runningSites = result.sites
        }
    }

    /// True when the active file tab is backed by a legacy `ChatTools.open` / `openMedia` payload.
    func hasLegacyPreview(for file: ChatFile) -> Bool {
        if let media = inlineMedia, media.name == file.path || media.name == file.title {
            return true
        }
        return path == file.path && (!versions.isEmpty || loading || failure != nil)
    }
    var fileQuery = ""
    var filesViewMode: ChatFilesViewMode = .grid
    var promptQuery = ""

    // A native sheet and a dock have different focus scopes. Only carry focus
    // across a width change, never across an ordinary close or a tab change.
    @ObservationIgnored private var focusedSearch: (owner: UUID, tool: ChatTool)?
    @ObservationIgnored private var pendingSearch: ChatTool?

    func setSearchFocus(_ focused: Bool, owner: UUID) {
        if focused, let selection {
            focusedSearch = (owner, selection)
        } else if focusedSearch?.owner == owner {
            focusedSearch = nil
        }
    }

    func transferSearchFocus() {
        pendingSearch = focusedSearch?.tool
    }

    func takeSearchFocus() -> Bool {
        defer { pendingSearch = nil }
        guard let pendingSearch else { return false }
        return pendingSearch == selection
    }
    private(set) var path: String?
    private(set) var attachment: (message: GramMessage, downloads: GramDownloadStore)?
    private(set) var failure: String?
    private(set) var loading = false
    private(set) var downloadProgress: DownloadProgress?
    private(set) var versions: [Version] = []
    var versionID: UUID?
    private(set) var openDocuments: [OpenDocument] = []
    private(set) var activeDocumentID: String?
    @ObservationIgnored private var documentCache: [String: CachedDocument] = [:]
    var nativePreview: GramPreview?
    private(set) var inlineMedia: ChatInlineMedia?
    /// The one player for `inlineMedia`, owned here so rebuilding the Preview view (tab switch,
    /// panel reopened, app back from the background) keeps its position and paused state
    /// instead of making a new player that starts again (post-merge review of #1310, F1/F2).
    @ObservationIgnored private(set) var mediaPlayer: ChatMediaPlayerController?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var directory: String?

    private func replaceInlineMedia(with media: ChatInlineMedia?) {
        if let old = inlineMedia, old.url != media?.url {
            GramPreviewRouter.discard(old.url)
        }
        mediaPlayer?.teardown()
        // Opened by a tap, so it plays once, the first time the Preview is on screen.
        mediaPlayer = media.map { ChatMediaPlayerController(url: $0.url, kind: $0.kind, autoPlay: true) }
        inlineMedia = media
    }

    struct DownloadProgress: Equatable {
        let received: Int
        let total: Int
        var fraction: Double? {
            total > 0 ? min(max(Double(received) / Double(total), 0), 1) : nil
        }
    }

    /// Preview caps:
    /// - Audio/video stream to disk and play from a cached file URL (`AVPlayer`), up to the Gram 100 MiB limit.
    /// - Images are downsampled via `CGImageSourceCreateThumbnailAtIndex` (`maxPixelSize: 4096`)
    ///   and memory-mapped from the download cache, so up to 50 MiB is safe.
    /// - Text/markdown/HTML/other documents stay at 32 MiB (cwd files are further capped by `ChatFilePolicy`).
    static let maxMediaBytes = HerdrClient.gramMaxFileBytes
    static let maxImageBytes = 50 * 1024 * 1024
    static let maxDocumentBytes = 32 * 1024 * 1024

    struct Version: Identifiable {
        let id = UUID()
        let date = Date()
        let data: Data
    }

    struct OpenDocument: Identifiable, Equatable {
        let id: String
        let path: String
        var displayName: String { (path as NSString).lastPathComponent }
    }

    private struct CachedDocument {
        let path: String
        let directory: String?
        let attachment: (message: GramMessage, downloads: GramDownloadStore)?
        var versions: [Version]
        var versionID: UUID?
        var failure: String?
    }

    private static let maxOpenDocuments = 8

    private static func documentID(path: String, directory: String?, attachmentID: String?) -> String {
        "\(directory ?? "")|\(attachmentID ?? "")|\(path)"
    }

    private func snapshotCurrentDocument() {
        guard let activeDocumentID, let path, inlineMedia == nil else { return }
        documentCache[activeDocumentID] = CachedDocument(
            path: path,
            directory: directory,
            attachment: attachment,
            versions: versions,
            versionID: versionID,
            failure: failure
        )
    }

    private func registerDocument(id: String, path: String) {
        if !openDocuments.contains(where: { $0.id == id }) {
            openDocuments.append(OpenDocument(id: id, path: path))
            while openDocuments.count > Self.maxOpenDocuments {
                let removed = openDocuments.removeFirst()
                if removed.id != id {
                    documentCache.removeValue(forKey: removed.id)
                }
            }
        }
        activeDocumentID = id
    }

    /// Switches to a previously opened document tab without re-reading from the machine.
    func selectDocument(_ id: String) {
        guard id != activeDocumentID || inlineMedia != nil else { return }
        request?.cancel()
        snapshotCurrentDocument()
        replaceInlineMedia(with: nil)
        guard let cached = documentCache[id] else { return }
        activeDocumentID = id
        path = cached.path
        directory = cached.directory
        attachment = cached.attachment
        versions = cached.versions
        versionID = cached.versionID
        failure = cached.failure
        loading = false
        downloadProgress = nil
    }

    func cancelDownload() {
        request?.cancel()
        request = nil
        loading = false
        downloadProgress = nil
        failure = "Download cancelled."
    }

    /// A file the chat names, read from the agent's machine. A Gram download path from
    /// an attachment prompt that is not there (the agent saved it elsewhere, or `/tmp`
    /// was cleaned) is read from the Gram message instead.
    private static func read(_ path: String, agent: AgentInfo, client: HerdrClient, isGuest: Bool = false) async throws -> Data {
        do {
            return try await client.chatFile(path: path, agent: agent)
        } catch ChatFileError.notFound {
            guard let id = GramAttachmentPrompt.messageID(forDownloadPath: path) else { throw ChatFileError.notFound }
            return isGuest ? try await client.gramGetFileChunked(id: id).data : try await client.gramGetFile(id: id).data
        } catch ChatFileError.unavailableForGuest {
            guard let id = GramAttachmentPrompt.messageID(forDownloadPath: path) else { throw ChatFileError.unavailableForGuest }
            return try await client.gramGetFileChunked(id: id).data
        }
    }

    func open(_ path: String, agent: AgentInfo?, client: HerdrClient,
              attachment: (message: GramMessage, downloads: GramDownloadStore)? = nil,
              isGuest: Bool = false) {
        if attachment == nil && refuses(path, cwd: agent?.cwd) { return }
        let chatFile = ChatFile(
            id: ChatFile.stableID(paneId: agent?.paneID ?? "", path: path),
            title: SidePanelTab.fallbackTitle(for: path),
            path: path,
            kind: ChatFileKind.classify(path: path, mime: attachment?.message.file?.mime),
            mime: attachment?.message.file?.mime ?? ChatFileKind.defaultMime(for: path),
            size: attachment?.message.file.map { Int($0.size) },
            namedAt: Int64(Date().timeIntervalSince1970 * 1000),
            exists: true,
            paneId: agent?.paneID ?? "",
            hostId: ""
        )
        // The text and image preview would refuse a PDF or an unknown type; the file viewer shows it or says why not.
        if attachment == nil && !ChatFile.hasTextOrImagePreview(path) {
            openChatFile(chatFile, cwd: agent?.cwd)
            return
        }
        request?.cancel()
        snapshotCurrentDocument()
        replaceInlineMedia(with: nil)
        let targetID = Self.documentID(path: path, directory: agent?.cwd, attachmentID: attachment?.message.id)
        if self.path != path || directory != agent?.cwd || self.attachment?.message.id != attachment?.message.id {
            versions = documentCache[targetID]?.versions ?? []
            self.path = path
            directory = agent?.cwd
        }
        registerDocument(id: targetID, path: path)
        panel.openFile(chatFile, cwd: agent?.cwd)
        self.attachment = attachment
        failure = nil
        versionID = nil
        downloadProgress = nil
        let isImage = ChatFilePreview.imageExtensions.contains((path as NSString).pathExtension.lowercased())
        let limit = isImage ? Self.maxImageBytes : Self.maxDocumentBytes
        if let file = attachment?.message.file, file.size > limit {
            loading = false
            failure = "This file (\(file.displaySize)) is too large to preview here. Open it in Gram."
            snapshotCurrentDocument()
            return
        }
        guard let agent else {
            loading = false
            failure = "This agent is no longer available."
            snapshotCurrentDocument()
            return
        }
        loading = true
        if let file = attachment?.message.file {
            downloadProgress = DownloadProgress(received: 0, total: Int(file.size))
        }
        request = Task { [weak self] in
            do {
                let data: Data
                if let attachment {
                    data = try await ChatGramAttachment.data(
                        attachment.message,
                        client: client,
                        downloads: attachment.downloads,
                        isGuest: isGuest
                    ) { [weak self] received, total in
                        guard let self, self.loading else { return }
                        self.downloadProgress = DownloadProgress(received: received, total: total)
                    }
                } else {
                    #if DEBUG
                    if ScreenshotMock.mode == .chatView, let fixture = ChatUXSmoke.file(path) {
                        data = fixture
                    } else {
                        data = try await Self.read(path, agent: agent, client: client, isGuest: isGuest)
                    }
                    #else
                    data = try await Self.read(path, agent: agent, client: client, isGuest: isGuest)
                    #endif
                }
                guard !Task.isCancelled, let self else { return }
                guard data.count <= limit else {
                    let sizeText = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                    failure = "This file (\(sizeText)) is too large to preview here."
                    loading = false
                    downloadProgress = nil
                    snapshotCurrentDocument()
                    return
                }
                if versions.first?.data != data {
                    versions.insert(Version(data: data), at: 0)
                    var bytes = versions.reduce(0) { $0 + $1.data.count }
                    while versions.count > 16 || bytes > limit {
                        bytes -= versions.removeLast().data.count
                    }
                }
                if let attachment, let file = attachment.message.file,
                   !isImage,
                   data.prefix(8192).contains(0) || file.mime == "application/pdf" {
                    let hit = await ChatGramAttachment.cachedOffMain(attachment.message.id)
                    guard !Task.isCancelled else { return }
                    nativePreview = try GramPreviewRouter.preview(data: data, name: file.name, mime: file.mime, cachedAt: hit?.url)
                    failure = "Open this file again to view it in the system viewer."
                } else {
                    versionID = versions.first?.id
                }
                loading = false
                downloadProgress = nil
                snapshotCurrentDocument()
            } catch {
                guard !Task.isCancelled, let self else { return }
                chatToolsLog.warning("ChatTools.open failed: \(String(describing: error), privacy: .public)")
                failure = ChatFileLoadError.plainMessage(for: error)
                loading = false
                downloadProgress = nil
                snapshotCurrentDocument()
            }
        }
    }

    func openMedia(_ message: GramMessage, agent: AgentInfo?, client: HerdrClient,
                   downloads: GramDownloadStore, isGuest: Bool = false) {
        guard let file = message.file,
              let kind = ChatMediaKind.classify(name: file.name, mime: file.mime) else { return }
        request?.cancel()
        replaceInlineMedia(with: nil)
        versions.removeAll()
        versionID = nil
        path = file.name
        directory = agent?.cwd
        let mediaFile = ChatFile(
            id: ChatFile.stableID(paneId: agent?.paneID ?? "", path: file.name),
            title: SidePanelTab.fallbackTitle(for: file.name),
            path: file.name,
            kind: ChatFileKind.classify(path: file.name, mime: file.mime),
            mime: file.mime,
            size: Int(file.size),
            namedAt: Int64(Date().timeIntervalSince1970 * 1000),
            exists: true,
            paneId: agent?.paneID ?? "",
            hostId: ""
        )
        panel.openFile(mediaFile)
        attachment = (message, downloads)
        failure = nil
        downloadProgress = nil
        let limit = Self.maxMediaBytes
        if file.size > limit {
            loading = false
            failure = "This file (\(file.displaySize)) is too large to preview here. Open it in Gram."
            return
        }
        guard agent != nil else {
            loading = false
            failure = "This agent is no longer available."
            return
        }
        loading = true
        downloadProgress = DownloadProgress(received: 0, total: Int(file.size))
        request = Task { [weak self] in
            do {
                let url = try await ChatGramAttachment.cachedFile(
                    message,
                    client: client,
                    downloads: downloads,
                    isGuest: isGuest
                ) { [weak self] received, total in
                    guard let self, self.loading else { return }
                    self.downloadProgress = DownloadProgress(received: received, total: total)
                }
                guard !Task.isCancelled, let self else { return }
                nativePreview = nil
                downloadProgress = nil
                replaceInlineMedia(with: ChatInlineMedia.make(message: message, file: file, url: url, kind: kind))
                loading = false
            } catch {
                guard !Task.isCancelled, let self else { return }
                chatToolsLog.warning("ChatTools.openMedia failed: \(String(describing: error), privacy: .public)")
                downloadProgress = nil
                failure = ChatFileLoadError.plainMessage(for: error, fallback: "This media file could not be played.")
                loading = false
            }
        }
    }

    deinit { request?.cancel() }
}

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias Radius = DesignTokens.Radius
private typealias TypeStyle = DesignTokens.Text

struct ChatToolsPanel<Terminal: View>: View {
    @Bindable var tools: ChatTools
    let model: ChatModel
    let client: HerdrClient
    let agent: AgentInfo?
    let paneID: String
    let hostID: String
    let isDocked: Bool
    let isFullSize: Bool
    let isPlaybackAllowed: Bool
    var isGuest: Bool = false
    var onToggleFullSize: (() -> Void)? = nil
    var onSaveMemory: (() -> Void)? = nil
    var onSendComment: ((_ text: String, _ attachments: [CommentAttachment]) -> Bool)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let select: (ChatTool?) -> Void
    @Environment(\.gramDownloads) private var downloads
    let jump: (String) -> Void
    let reuse: (String) -> Void
    @ViewBuilder let terminal: () -> Terminal

    @State private var searchOwner = UUID()
    @FocusState private var searchFocused: Bool
    @State private var saveTrigger = 0
    @State private var shareTrigger = 0
    @State private var showLegacyExporter = false
    @State private var legacyExportData = Data()
    @State private var legacyExportFilename = "file"
    @State private var legacyShareURL: URL?
    @State private var showLegacyShareSheet = false
    @State private var siteProxyCapable = false

    private var sourceProvider: @Sendable (ChatFile) -> (any ChatFileRangeSource)? {
        let client = self.client
        let agent = self.agent
        return { _ in
            guard let agent else { return nil }
            return HerdrClientChatFileSource(client: client, agent: agent)
        }
    }

    private var resolvedFiles: [ChatFile] {
        let cwd = agent?.cwd
        let raw: [ChatFile]
        if let serverFiles = tools.serverFiles {
            raw = serverFiles
        } else {
            raw = tools.fallbackFiles(from: model, paneID: paneID, hostID: hostID, cwd: cwd ?? "")
        }
        return raw.filter { !ChatFile.isBlockedSecretOrHiddenPath($0.path, cwd: cwd) }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle()
                .fill(Palette.hairlineQuiet)
                .frame(height: Size.hairline)
            contentArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.panelEscape, escapeAction)
        }
        .foregroundStyle(Palette.text)
        .background(Palette.ground)
        .modifier(ChatToolsPanelChrome(isDocked: isDocked))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-tools-panel")
        .environment(\.openChatFile) { file in
            tools.openChatFile(file, cwd: agent?.cwd)
            onSaveMemory?()
        }
        .environment(\.chatFileSourceProvider, sourceProvider)
        .gramFileViewer($tools.nativePreview)
        .fileExporter(
            isPresented: $showLegacyExporter,
            document: ChatFileExportDocument(data: legacyExportData),
            contentType: UTType(filenameExtension: (legacyExportFilename as NSString).pathExtension) ?? .data,
            defaultFilename: legacyExportFilename
        ) { _ in }
        .sheet(isPresented: $showLegacyShareSheet, onDismiss: {
            if let url = legacyShareURL, tools.inlineMedia?.url != url {
                ChatFileTempStore.discard(url)
            }
            legacyShareURL = nil
        }) {
            if let url = legacyShareURL {
                ChatFileShareSheet(url: url)
            }
        }
        .background { keyboardShortcuts }
        .background {
            PanelEscapeKey(activeTab: tools.panel.activeTab?.id, action: escapeAction)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onAppear {
            if tools.takeSearchFocus() { searchFocused = true }
        }
        .onChange(of: searchFocused) { _, focused in
            tools.setSearchFocus(focused, owner: searchOwner)
        }
        .onDisappear { tools.setSearchFocus(false, owner: searchOwner) }
        .task(id: paneID) {
            // Guest tools use the granted conversation and files, not host-wide discovery.
            guard !isGuest else { return }
            await tools.refreshAgentFiles(client: client, paneID: paneID, hostID: hostID, cwd: agent?.cwd)
            await tools.refreshRunningSites(client: client, paneID: paneID, machineID: agent?.machineID)
        }
        .task(id: "\(hostID)|\(paneID)|side-panel-events") {
            await listenForSidePanelEvents()
        }
        .task(id: "\(hostID)|\(paneID)|start-sites|\(tools.panel.isStartPage)|\(siteProxyCapable)") {
            await watchStartPageSites()
        }
    }

    // MARK: - Top bar (single row of tabs + plus, share / full size / close on the right)

    private var topBar: some View {
        let showStartHeader = tools.panel.tabs.isEmpty && tools.panel.isStartPage
        return HStack(spacing: Space.stackMedium) {
            if showStartHeader {
                Text("Made in this chat")
                    .font(Typography.app(TypeStyle.BarTitle.size, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("chat-tools-title")
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Space.stackSmall) {
                        ForEach(tools.panel.tabs) { tab in
                            tabPill(tab)
                        }
                        plusButton
                    }
                    .padding(.vertical, Space.stackTight)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 30)
                        .onEnded { value in
                            guard !isDocked, abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                            if value.translation.width < -30 {
                                if tools.panel.selectNextTab() { onSaveMemory?() }
                            } else if value.translation.width > 30 {
                                if tools.panel.selectPreviousTab() { onSaveMemory?() }
                            }
                        }
                )
            }

            HStack(spacing: Space.stackSmall) {
                if let activeFile = tools.panel.activeTab?.file,
                   !ChatFile.isBlockedSecretOrHiddenPath(activeFile.path, cwd: agent?.cwd) {
                    if tools.hasLegacyPreview(for: activeFile),
                       tools.versions.count > 1 || (tools.failure != nil && !tools.versions.isEmpty) {
                        Menu {
                            ForEach(tools.versions) { version in
                                Button {
                                    tools.versionID = version.id
                                } label: {
                                    let title = version.date.formatted(date: .abbreviated, time: .standard)
                                    if tools.versionID == version.id {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: Size.icon - 2, weight: .medium))
                                .foregroundStyle(Palette.textDim)
                                .frame(width: Size.control, height: Size.control)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Saved versions")
                        .accessibilityIdentifier("side-panel-versions")
                        .help("Saved versions")
                    }

                    Button {
                        triggerActiveFileExport(activeFile, share: false)
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: Size.icon - 2, weight: .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: Size.control, height: Size.control)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Save \(activeFile.title)")
                    .accessibilityIdentifier("side-panel-save")
                    .help("Save")

                    Button {
                        triggerActiveFileExport(activeFile, share: true)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: Size.icon - 2, weight: .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: Size.control, height: Size.control)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Share \(activeFile.title)")
                    .accessibilityIdentifier("side-panel-share")
                    .help("Share")
                } else if tools.panel.activeTab == .browser, let url = tools.browserShareURL {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: Size.icon - 2, weight: .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: Size.control, height: Size.control)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Share page")
                    .accessibilityIdentifier("side-panel-share")
                    .help("Share")
                }

                if let onToggleFullSize {
                    Button(action: onToggleFullSize) {
                        Image(systemName: isFullSize
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: Size.icon - 2, weight: .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: Size.control, height: Size.control)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(isFullSize ? "Exit full size" : "Full size")
                    .accessibilityIdentifier("side-panel-fullsize")
                    .help(isFullSize ? "Exit full size" : "Full size")
                }

                Button { select(nil) } label: {
                    Image(systemName: isDocked ? "sidebar.right" : "xmark")
                        .font(.system(size: Size.icon - 2, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: Size.control, height: Size.control)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close panel")
                .accessibilityIdentifier("chat-tools-close")
                .help("Close panel")
            }
        }
        .buttonStyle(.plain)
        .frame(minHeight: Size.topBarRow)
        .padding(.horizontal, Space.stackLarge)
        .padding(.vertical, Space.stackSmall)
    }

    private func tabPill(_ tab: SidePanelTab) -> some View {
        let active = tools.panel.selection == .tab(tab.id)
        return HStack(spacing: Space.stackSmall) {
            Button {
                tools.panel.selectTab(tab.id)
                if case .file(let file) = tab, let doc = tools.openDocuments.first(where: { $0.path == file.path }) {
                    tools.selectDocument(doc.id)
                }
                onSaveMemory?()
            } label: {
                HStack(spacing: Space.stackSmall) {
                    Image(systemName: tab.systemImage)
                        .font(.system(size: TypeStyle.PillDetail.size, weight: .medium))
                        .foregroundStyle(active ? Palette.text : Palette.textDim)
                    Text(tab.title)
                        .font(Typography.app(TypeStyle.PillDetail.size, active ? .semibold : .regular))
                        .foregroundStyle(active ? Palette.text : Palette.textDim)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(tab.title)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("side-panel-tab-" + tab.id)

            if active {
                Button {
                    tools.panel.closeTab(tab.id)
                    onSaveMemory?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: TypeStyle.MarkerPill.size, weight: .semibold))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: Size.statusBadge, height: Size.statusBadge)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close \(tab.title)")
                .accessibilityIdentifier("side-panel-close-tab-" + tab.id)
            }
        }
        .padding(.leading, Space.stackLarge)
        .padding(.trailing, active ? Space.stackSmall : Space.stackLarge)
        .frame(minHeight: Size.control)
        .background(
            active ? Palette.surfaceRaised : Color.clear,
            in: Capsule()
        )
    }

    private var plusButton: some View {
        let active = tools.panel.isStartPage
        return Button {
            tools.panel.openStartPage()
            onSaveMemory?()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: Size.icon - 2, weight: .medium))
                .foregroundStyle(active ? Palette.text : Palette.textDim)
                .frame(width: Size.control, height: Size.control)
                .background(active ? Palette.surfaceRaised : Color.clear, in: Circle())
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Made in this chat")
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("side-panel-plus")
        .help("Made in this chat")
    }

    // MARK: - Content area

    @ViewBuilder
    private var contentArea: some View {
        if tools.panel.isStartPage {
            SidePanelStartPage(
                files: resolvedFiles,
                showHeadingInBody: !tools.panel.tabs.isEmpty,
                isLoading: tools.loadingFiles,
                onOpenFile: { file in
                    tools.openChatFile(file)
                    onSaveMemory?()
                },
                onOpenTool: { tool in
                    tools.panel.openTool(tool)
                    onSaveMemory?()
                },
                showsBrowser: siteProxyCapable,
                onOpenBrowser: {
                    tools.panel.openBrowser()
                    onSaveMemory?()
                },
                sites: tools.runningSites,
                onOpenSite: { site in
                    tools.panel.openBrowser(site: site)
                    onSaveMemory?()
                }
            )
        } else if let activeTab = tools.panel.activeTab {
            switch activeTab {
            case .file(let file):
                fileStage(file)
            case .browser:
                LiveBrowserView(
                    client: client,
                    paneID: paneID,
                    isGuest: isGuest,
                    requestedURL: $tools.panel.browserRequestedURL,
                    requestedSite: $tools.panel.browserRequestedSite,
                    openedByAgent: $tools.panel.browserOpenedByAgent,
                    shareURL: $tools.browserShareURL,
                    onSendComment: onSendComment
                )
                .id(paneID)
            case .terminal:
                terminal().background(Palette.groundMachine)
            case .prompts:
                ChatToolHistory(tools: tools, model: model, client: client, jump: jump, reuse: reuse, focused: $searchFocused)
            case .files:
                ChatToolFiles(client: client, agent: agent, isGuest: isGuest, query: $tools.fileQuery,
                              viewMode: $tools.filesViewMode, focused: $searchFocused) { message in
                    guard let file = message.file else { return }
                    if ChatMediaKind.classify(name: file.name, mime: file.mime) != nil {
                        tools.openMedia(message, agent: agent, client: client, downloads: downloads, isGuest: isGuest)
                    } else {
                        tools.open(file.name, agent: agent, client: client, attachment: (message, downloads), isGuest: isGuest)
                    }
                    onSaveMemory?()
                }
            }
        }
    }

    private func triggerActiveFileExport(_ file: ChatFile, share: Bool) {
        if tools.hasLegacyPreview(for: file) {
            if let mediaURL = tools.inlineMedia?.url {
                if share {
                    legacyShareURL = mediaURL
                    showLegacyShareSheet = true
                } else if let data = try? Data(contentsOf: mediaURL) {
                    legacyExportData = data
                    legacyExportFilename = file.filename
                    showLegacyExporter = true
                }
                return
            }
            if let version = tools.versions.first(where: { $0.id == tools.versionID }) ?? tools.versions.first {
                if share {
                    if let url = try? ChatFileTempStore.writeTemp(data: version.data, filename: file.filename) {
                        legacyShareURL = url
                        showLegacyShareSheet = true
                    }
                } else {
                    legacyExportData = version.data
                    legacyExportFilename = file.filename
                    showLegacyExporter = true
                }
            }
            return
        }
        if share {
            shareTrigger += 1
        } else {
            saveTrigger += 1
        }
    }

    @ViewBuilder
    private func fileStage(_ file: ChatFile) -> some View {
        if tools.hasLegacyPreview(for: file) {
            preview
        } else {
            #if DEBUG
            let fixtureData = SidePanelFixture.current?.preloadedData(for: file)
            let fixtureLoader = SidePanelFixture.current?.pageAssetLoader(for: file)
            #else
            let fixtureData: Data? = nil
            let fixtureLoader: InteractivePageAssetLoader? = nil
            #endif
            DocumentCommentStage(
                file: file,
                viewerControls: tools.viewerControls,
                onSendComment: onSendComment
            ) {
                ChatFileViewer(
                    file: file,
                    controls: $tools.viewerControls,
                    preloadedData: fixtureData,
                    pageAssetLoader: fixtureLoader,
                    agentWorkingDirectory: agent?.workingDirectory,
                    keptFor: ChatToolsAgentKey(machine: hostID, paneID: paneID),
                    reloadTrigger: tools.panel.openGeneration(for: file.id),
                    saveTrigger: saveTrigger,
                    shareTrigger: shareTrigger
                )
                .id(file.id)
            }
        }
    }

    // MARK: - Keyboard shortcuts (iPad hardware keyboard)

    /// Escape leaves full size, or closes a panel that is not docked; nil when it has nothing to do.
    private var escapeAction: (@MainActor () -> Void)? {
        if isFullSize, let onToggleFullSize { return { onToggleFullSize() } }
        guard !isDocked else { return nil }
        let select = self.select
        return { select(nil) }
    }

    @ViewBuilder
    private var keyboardShortcuts: some View {
        Group {
            Button("") {
                tools.panel.openStartPage()
                onSaveMemory?()
            }
            .keyboardShortcut("t", modifiers: .command)

            Button("") {
                if let active = tools.panel.activeTab {
                    tools.panel.closeTab(active.id)
                    onSaveMemory?()
                } else {
                    select(nil)
                }
            }
            .keyboardShortcut("w", modifiers: .command)

            Button("") {
                if tools.panel.selectPreviousTab() { onSaveMemory?() }
            }
            .keyboardShortcut("[", modifiers: [.command, .shift])

            Button("") {
                if tools.panel.selectNextTab() { onSaveMemory?() }
            }
            .keyboardShortcut("]", modifiers: [.command, .shift])

            if let escapeAction {
                Button("") { escapeAction() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: - Live server events (`agent.files_changed`, `pane.tool_requested`)

    private func listenForSidePanelEvents() async {
        guard !isGuest else { return }
        #if DEBUG
        if SidePanelFixture.current != nil {
            siteProxyCapable = true
            return
        }
        #endif
        let canProxySites = SiteProxyAccess.canUseBrowser(
            siteProxyCapable: await client.siteProxyCapable(),
            paneID: paneID,
            machineID: agent?.machineID
        )
        siteProxyCapable = canProxySites
        guard !paneID.isEmpty else { return }
        let includeFiles = await client.agentFilesCapable()
        let stream = client.subscribeSidePanelEvents(paneID: paneID, includeAgentFiles: includeFiles)
        do {
            for try await line in stream {
                if Task.isCancelled { break }
                switch line {
                case .filesChanged(let event):
                    if event.paneID == paneID, event.revision != tools.filesRevision {
                        await tools.refreshAgentFiles(client: client, paneID: paneID, hostID: hostID, cwd: agent?.cwd)
                    }
                case .toolRequested(let request):
                    if request.paneID == nil || request.paneID == paneID {
                        let browserAllowed = SiteProxyAccess.canUseBrowser(
                            siteProxyCapable: await client.siteProxyCapable(),
                            paneID: paneID,
                            machineID: agent?.machineID
                        )
                        siteProxyCapable = browserAllowed
                        tools.panel.applyToolRequest(
                            request,
                            paneId: paneID,
                            hostId: hostID,
                            agentName: agent?.name,
                            allowBrowser: browserAllowed
                        )
                        onSaveMemory?()
                    }
                case .started, .other:
                    break
                }
            }
        } catch {
            // Older servers that do not support these subscription types simply fall back to local extraction.
        }
    }

    private func watchStartPageSites() async {
        guard !isGuest, tools.panel.isStartPage, siteProxyCapable, !paneID.isEmpty else { return }
        #if DEBUG
        if SidePanelFixture.current != nil { return }
        #endif
        await tools.refreshRunningSites(client: client, paneID: paneID, machineID: agent?.machineID)
        let stream = client.subscribeSiteListChanged(paneID: paneID)
        do {
            for try await line in stream {
                if Task.isCancelled { break }
                if case .listChanged = line {
                    await tools.refreshRunningSites(client: client, paneID: paneID, machineID: agent?.machineID)
                }
            }
        } catch {
            // Older servers without `site.list_changed` keep the initial snapshot.
        }
    }

    @ViewBuilder private var preview: some View {
        if let media = tools.inlineMedia, let player = tools.mediaPlayer {
            ChatMediaPreview(media: media, controller: player, isPlaybackAllowed: isPlaybackAllowed) {
                tools.panel.openTool(.files)
                onSaveMemory?()
            }
            .id(media.id)
        } else if let path = tools.path {
            VStack(spacing: 0) {
                if let version = tools.versions.first(where: { $0.id == tools.versionID }) {
                    if version.id != tools.versions.first?.id || tools.failure != nil {
                        Text("Saved preview · \(version.date.formatted())")
                            .font(Typography.app(TypeStyle.PillDetail.size)).foregroundStyle(Palette.textDim)
                            .padding(.vertical, Space.stackTight)
                    }
                    let filename = (path as NSString).lastPathComponent
                    ChatFilePreview(
                        path: path,
                        data: version.data,
                        isLoading: tools.loading,
                        onSave: {
                            legacyExportData = version.data
                            legacyExportFilename = filename
                            showLegacyExporter = true
                        },
                        onShare: {
                            if let url = try? ChatFileTempStore.writeTemp(data: version.data, filename: filename) {
                                legacyShareURL = url
                                showLegacyShareSheet = true
                            }
                        }
                    ) {
                        tools.open(path, agent: agent, client: client, attachment: tools.attachment, isGuest: isGuest)
                    }
                    .id(version.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let failure = tools.failure {
                    ChatToolMessage(text: failure)
                } else if tools.loading, tools.attachment != nil {
                    ChatToolDownloadProgress(
                        name: (path as NSString).lastPathComponent,
                        progress: tools.downloadProgress,
                        onCancel: { tools.cancelDownload() }
                    )
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
            }
        } else {
            SidePanelStartPage(
                files: resolvedFiles,
                showHeadingInBody: !tools.panel.tabs.isEmpty,
                isLoading: tools.loadingFiles,
                onOpenFile: { file in
                    tools.openChatFile(file)
                    onSaveMemory?()
                },
                onOpenTool: { tool in
                    tools.panel.openTool(tool)
                    onSaveMemory?()
                },
                showsBrowser: siteProxyCapable,
                onOpenBrowser: {
                    tools.panel.openBrowser()
                    onSaveMemory?()
                },
                sites: tools.runningSites,
                onOpenSite: { site in
                    tools.panel.openBrowser(site: site)
                    onSaveMemory?()
                }
            )
        }
    }
}

private struct ChatToolHistory: View {
    @Bindable var tools: ChatTools
    let model: ChatModel
    let client: HerdrClient
    let jump: (String) -> Void
    let reuse: (String) -> Void
    let focused: FocusState<Bool>.Binding
    @State private var stalled = false

    private struct Prompt: Identifiable {
        let id: String
        let text: String
        let draft: String
        let date: Date
        let startsDay: Bool
    }

    private var prompts: [Prompt] {
        let query = tools.promptQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let calendar = Calendar.current
        var previous: Date?
        return model.turns.reversed().compactMap { turn in
            guard turn.startMs > 0, let author = turn.promptAuthor, turn.promptOrigin != .other else { return nil }
            let draft = turn.attachmentPrompt?.caption ?? turn.promptText ?? ""
            let content = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? AgentPromptHistoryItem.promptExcerpt(for: turn) : draft
            guard let content else { return nil }
            let text: String
            if case .guest(let name, _) = author { text = "\(name ?? "Guest"): \(content)" }
            else { text = content }
            guard query.isEmpty || text.localizedCaseInsensitiveContains(query) else { return nil }
            let date = Date(timeIntervalSince1970: Double(turn.startMs) / 1000)
            let startsDay = previous.map { !calendar.isDate($0, inSameDayAs: date) } ?? true
            previous = date
            return Prompt(id: turn.id, text: text, draft: draft, date: date, startsDay: startsDay)
        }
    }

    var body: some View {
        let matches = prompts
        let now = Date()
        VStack(spacing: 0) {
            InlineSearchField(placeholder: "Search prompts…", text: $tools.promptQuery, focus: focused,
                              identifierPrefix: "chat-tools-prompts")
                .padding(.horizontal, Space.stackLarge)
                .padding(.top, 4)
                .padding(.bottom, Space.stackMedium)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matches) { item in
                        if item.startsDay {
                            Text(ChatPromptFormatting.dayGroupTitle(for: item.date, now: now))
                                .font(Typography.microLabel)
                                .tracking(DesignTokens.Text.MicroLabel.tracking)
                                .textCase(.uppercase)
                                .foregroundStyle(Palette.textFaint)
                                .padding(.top, 10)
                                .padding(.bottom, 6)
                                .padding(.horizontal, 6)
                        }
                        row(item, now: now)
                    }
                    if model.hasOlder {
                        if stalled || model.olderFailed {
                            Button("Try earlier prompts again") {
                                stalled = false
                                Task { await page() }
                            }.padding(Space.stackMedium).gramGlass(Capsule())
                                .padding(.top, Space.stackLarge)
                        } else {
                            // Filtered lists keep paging until results fill the viewport or history ends.
                            ProgressView().frame(maxWidth: .infinity).padding()
                                .task(id: model.turnsRevision) { await page() }
                        }
                    } else if matches.isEmpty {
                        ChatToolMessage(text: tools.promptQuery.isEmpty ? "No prompts in this conversation yet." : "No matching prompts.")
                    }
                }
                .padding(.horizontal, Space.stackLarge)
                .padding(.bottom, Space.screenInset)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func page() async {
        guard model.hasOlder, !model.loadingOlder, !Task.isCancelled else { return }
        let revision = model.turnsRevision
        _ = await model.loadOlder(client: client)
        if !Task.isCancelled && model.hasOlder && revision == model.turnsRevision { stalled = true }
    }

    /// Flat hairline row (4A): 2-line prompt text, compact relative age, and quiet `+` reuse button.
    private func row(_ item: Prompt, now: Date) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Button { jump(item.id) } label: {
                    Text(item.text)
                        .font(Typography.app(TypeStyle.PillDetail.size))
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityHint("Jump to prompt")

                HStack(spacing: 4) {
                    Text(ChatPromptFormatting.compactAge(for: item.date, now: now))
                        .font(Typography.machine(TypeStyle.CardSubtitle.size))
                        .foregroundStyle(Palette.textFaint)
                        .monospacedDigit()
                    if !item.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button { reuse(item.draft) } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Palette.textDim)
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .hoverEffect(.highlight)
                        .accessibilityLabel("Add to draft")
                        .accessibilityIdentifier("chat-tools-reuse-" + item.id)
                    }
                }
            }
            .buttonStyle(.plain)
            .padding(.vertical, 10)
            .padding(.horizontal, 8)
            Rectangle()
                .fill(Palette.hairlineQuiet)
                .frame(height: Size.hairline)
        }
    }
}

/// The docked panel's rounded edge; covering the chat, the panel is square. One view for both:
/// an `if` here would rebuild the open tool when a rotation or a resize turns one into the other.
private struct ChatToolsPanelChrome: ViewModifier {
    let isDocked: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: isDocked ? DesignTokens.Radius.group : 0, style: .continuous)
        content
            .clipShape(shape)
            .overlay {
                shape
                    .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
                    .opacity(isDocked ? 1 : 0)
                    .allowsHitTesting(false)
            }
    }
}

private struct ChatToolMessage: View {
    let text: String
    var body: some View {
        Text(text).font(Typography.app(TypeStyle.PillDetail.size)).foregroundStyle(Palette.textDim)
            .multilineTextAlignment(.center).padding(Space.screenInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ChatToolDownloadProgress: View {
    let name: String
    let progress: ChatTools.DownloadProgress?
    let onCancel: () -> Void

    private var statusText: String {
        guard let progress, progress.total > 0 else { return "Downloading…" }
        let received = ByteCountFormatter.string(fromByteCount: Int64(progress.received), countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: Int64(progress.total), countStyle: .file)
        return "\(received) of \(total)"
    }

    var body: some View {
        VStack(spacing: Space.stackMedium) {
            Text(name)
                .font(Typography.app(TypeStyle.PillName.size, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
            ProgressBar(label: "Downloading \(name)", fraction: progress?.fraction)
                .accessibilityIdentifier("chat-preview-download-progress")
            Text(statusText)
                .font(Typography.app(TypeStyle.PillDetail.size))
                .foregroundStyle(Palette.textDim)
                .monospacedDigit()
                .accessibilityIdentifier("chat-preview-download-status")
            Button("Cancel", action: onCancel)
                .buttonStyle(.plain)
                .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                .foregroundStyle(Palette.brand)
                .accessibilityIdentifier("chat-preview-download-cancel")
        }
        .frame(maxWidth: Size.sidebarMin)
        .padding(Space.screenInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-preview-downloading")
    }
}
