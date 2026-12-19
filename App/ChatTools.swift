import SwiftUI
import HerdrKit

enum ChatTool: String, CaseIterable {
    case preview = "Preview", terminal = "Terminal", prompts = "Prompts", files = "Files"

    var icon: String {
        switch self {
        case .preview: "doc.richtext"
        case .terminal: "terminal"
        case .prompts: "clock.arrow.circlepath"
        case .files: "folder"
        }
    }
}

/// The tools panel each agent had open, by pane, for this run of the app. A pane's page is
/// rebuilt when the reader goes to another agent and back; the panel comes back as it was.
@MainActor enum ChatToolsMemory {
    static var open: [String: ChatTool] = [:]
}

/// One per pane (owner or guest with `guest_tools`). Only explicit opens read from the
/// machine. Switching tabs, folding the phone and restoring the app never re-read a file.
@MainActor @Observable
final class ChatTools {
    var selection: ChatTool? {
        didSet { if let selection { lastSelection = selection } }
    }
    private(set) var lastSelection: ChatTool = .files
    var fileQuery = ""
    var promptQuery = ""
    private(set) var path: String?
    private(set) var attachment: (message: GramMessage, downloads: GramDownloadStore)?
    private(set) var failure: String?
    private(set) var loading = false
    private(set) var versions: [Version] = []
    var versionID: UUID?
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

    struct Version: Identifiable {
        let id = UUID()
        let date = Date()
        let data: Data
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
        request?.cancel()
        replaceInlineMedia(with: nil)
        if self.path != path || directory != agent?.cwd || self.attachment?.message.id != attachment?.message.id {
            versions.removeAll()
            self.path = path
            directory = agent?.cwd
        }
        self.attachment = attachment
        failure = nil
        versionID = nil
        let limit = 32 * 1024 * 1024
        if let file = attachment?.message.file, file.size > limit {
            loading = false
            failure = "This file is too large to preview here. Open it in Gram."
            return
        }
        guard let agent else {
            loading = false
            failure = "This agent is no longer available."
            return
        }
        loading = true
        request = Task { [weak self] in
            do {
                let data: Data
                if let attachment {
                    data = try await ChatGramAttachment.data(attachment.message, client: client, downloads: attachment.downloads, isGuest: isGuest)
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
                    failure = "This file is too large to preview here."
                    loading = false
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
                   !ChatFilePreview.imageExtensions.contains((path as NSString).pathExtension.lowercased()),
                   data.prefix(8192).contains(0) || file.mime == "application/pdf" {
                    let hit = await ChatGramAttachment.cachedOffMain(attachment.message.id)
                    guard !Task.isCancelled else { return }
                    nativePreview = try GramPreviewRouter.preview(data: data, name: file.name, mime: file.mime, cachedAt: hit?.url)
                    failure = "Open this file again to view it in the system viewer."
                } else {
                    versionID = versions.first?.id
                }
                loading = false
            } catch {
                guard !Task.isCancelled, let self else { return }
                failure = error.localizedDescription
                loading = false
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
        attachment = (message, downloads)
        failure = nil
        let limit = 32 * 1024 * 1024
        if file.size > limit {
            loading = false
            failure = "This file is too large to preview here. Open it in Gram."
            return
        }
        guard agent != nil else {
            loading = false
            failure = "This agent is no longer available."
            return
        }
        loading = true
        request = Task { [weak self] in
            do {
                let url = try await ChatGramAttachment.cachedFile(message, client: client, downloads: downloads, isGuest: isGuest)
                guard !Task.isCancelled, let self else { return }
                nativePreview = nil
                replaceInlineMedia(with: ChatInlineMedia.make(message: message, file: file, url: url, kind: kind))
                loading = false
            } catch {
                guard !Task.isCancelled, let self else { return }
                failure = error.localizedDescription
                loading = false
            }
        }
    }

    deinit { request?.cancel() }
}

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias TypeStyle = DesignTokens.Text

struct ChatToolsPanel<Terminal: View>: View {
    @Bindable var tools: ChatTools
    let model: ChatModel
    let client: HerdrClient
    let agent: AgentInfo?
    let isDocked: Bool
    let isPlaybackAllowed: Bool
    var isGuest: Bool = false
    @Namespace private var toolSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let select: (ChatTool?) -> Void
    @Environment(\.gramDownloads) private var downloads
    let jump: (String) -> Void
    let reuse: (String) -> Void
    @ViewBuilder let terminal: () -> Terminal

    var body: some View {
        let panelShape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: Space.stackLarge) {
                HStack(spacing: 0) {
                    ForEach(ChatTool.allCases, id: \.self) { tool in
                        let active = tools.lastSelection == tool
                        Button { select(tool) } label: {
                            Image(systemName: tool.icon)
                                .font(.system(size: Size.icon, weight: .medium))
                                .foregroundStyle(active ? Palette.text : Palette.textDim)
                                .frame(width: Size.switchWidth, height: Size.control)
                                .background {
                                    if active {
                                        Capsule().fill(Palette.text.opacity(0.12))
                                            .matchedGeometryEffect(id: "chat-tool-selection", in: toolSelection)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(tool.rawValue)
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .accessibilityIdentifier("chat-tool-" + tool.rawValue.lowercased())
                        .help(tool.rawValue)
                    }
                }
                .animation(reduceMotion ? nil : AppMotion.sidebar(reduceMotion: false), value: tools.lastSelection)
                .padding(Space.stackTight)
                .gramGlass(Capsule(), interactive: false)

                Text(tools.lastSelection.rawValue)
                    .font(Typography.app(TypeStyle.PillName.size, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("chat-tools-title")

                Spacer(minLength: 0)

                Button { select(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: Size.icon, weight: .medium))
                        .frame(width: Size.control, height: Size.control)
                        .gramGlass(Circle())
                }
                .accessibilityLabel("Close chat tools")
                .accessibilityIdentifier("chat-tools-close")
                .help("Close chat tools")
            }
            .buttonStyle(.plain)
            .frame(minHeight: Size.topBarRow)
            .padding(.horizontal, Space.stackLarge)
            .padding(.top, Space.stackSmall)
            .padding(.bottom, Space.stackMedium)
            Divider()
            Group {
                // The outgoing view remains on screen for the slide. Keep its actual
                // document, prompt list or terminal visible through the last frame.
                switch tools.lastSelection {
                case .terminal: terminal().background(Palette.groundMachine)
                case .preview: preview
                case .prompts:
                    ChatToolHistory(tools: tools, model: model, client: client, jump: jump, reuse: reuse)
                case .files:
                    ChatToolFiles(client: client, agent: agent, isGuest: isGuest, query: $tools.fileQuery) { message in
                        guard let file = message.file else { return }
                        // Media plays in the Preview tab whether the panel sits beside the chat
                        // or covers it; it never jumps to a full-screen viewer.
                        if ChatMediaKind.classify(name: file.name, mime: file.mime) != nil {
                            select(.preview)
                            tools.openMedia(message, agent: agent, client: client, downloads: downloads, isGuest: isGuest)
                        } else {
                            select(.preview)
                            tools.open(file.name, agent: agent, client: client, attachment: (message, downloads), isGuest: isGuest)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Palette.text)
        .background(Palette.ground)
        .modifier(ChatToolsPanelChrome(isDocked: isDocked, shape: panelShape))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-tools-panel")
        .gramFileViewer($tools.nativePreview)
    }

    @ViewBuilder private var preview: some View {
        if let media = tools.inlineMedia, let player = tools.mediaPlayer {
            ChatMediaPreview(media: media, controller: player, isPlaybackAllowed: isPlaybackAllowed) {
                select(.files)
            }
            .id(media.id)
        } else if let path = tools.path {
            VStack(spacing: 0) {
                HStack(spacing: Space.stackSmall) {
                    Text(path).font(Typography.app(TypeStyle.PillDetail.size)).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("chat-preview-path")
                    if tools.versions.count > 1 || (tools.failure != nil && !tools.versions.isEmpty) {
                        Menu {
                            ForEach(tools.versions) { version in
                                Button {
                                    tools.versionID = version.id
                                } label: {
                                    let title = version.date.formatted(date: .abbreviated, time: .standard)
                                    if tools.versionID == version.id { Label(title, systemImage: "checkmark") }
                                    else { Text(title) }
                                }
                            }
                        } label: {
                            Image(systemName: "clock.arrow.circlepath").frame(width: Size.topBarRow, height: Size.topBarRow)
                        }
                        .accessibilityLabel("Versions opened here")
                        .disabled(tools.loading)
                    }
                    Button { tools.open(path, agent: agent, client: client, attachment: tools.attachment, isGuest: isGuest) } label: {
                        Image(systemName: "arrow.clockwise").frame(width: Size.control, height: Size.control)
                            .gramGlass(Circle())
                    }
                    .accessibilityLabel("Reload file").disabled(tools.loading)
                }
                .padding(.horizontal, Space.stackLarge)
                .padding(.vertical, Space.stackSmall)
                Divider()
                if let version = tools.versions.first(where: { $0.id == tools.versionID }) {
                    if version.id != tools.versions.first?.id || tools.failure != nil {
                        Text("Saved preview · \(version.date.formatted())")
                            .font(Typography.app(TypeStyle.PillDetail.size)).foregroundStyle(Palette.textDim)
                    }
                    ChatFilePreview(path: path, data: version.data).id(version.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let failure = tools.failure {
                    ChatToolMessage(text: failure)
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
            }
        } else {
            VStack(spacing: Space.stackMedium) {
                Text("Tap a filename in chat to preview it here.").multilineTextAlignment(.center)
                Button("Browse Gram files") { select(.files) }.buttonStyle(.plain)
                    .padding(Space.stackLarge).gramGlass(Capsule())
            }
            .font(Typography.app(TypeStyle.PillName.size))
            .padding(Space.screenInset)
        }
    }
}

private struct ChatToolHistory: View {
    @Bindable var tools: ChatTools
    @ObservedObject var model: ChatModel
    let client: HerdrClient
    let jump: (String) -> Void
    let reuse: (String) -> Void
    @FocusState private var focused: Bool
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
            if case .guest(let name) = author { text = "\(name ?? "Guest"): \(content)" }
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
        VStack(spacing: 0) {
            InlineSearchField(placeholder: "Search prompts", text: $tools.promptQuery, focus: $focused,
                              identifierPrefix: "chat-tools-prompts")
                .padding(.horizontal, Space.screenInset)
                .padding(.vertical, Space.stackMedium)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Space.stackMedium) {
                    ForEach(matches) { item in
                        if item.startsDay {
                            Text(item.date.formatted(.dateTime.weekday(.wide).month().day().year()))
                                .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                                .foregroundStyle(Palette.textDim)
                                .padding(.top, Space.stackMedium)
                        }
                        row(item)
                    }
                    if model.hasOlder {
                        if stalled || model.olderFailed {
                            Button("Try earlier prompts again") {
                                stalled = false
                                Task { await page() }
                            }.padding(Space.stackMedium).gramGlass(Capsule())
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

    private func row(_ item: Prompt) -> some View {
        HStack(spacing: Space.stackMedium) {
            Button { jump(item.id) } label: {
                VStack(alignment: .leading, spacing: Space.stackSmall) {
                    Text(item.text).font(Typography.app(TypeStyle.PillName.size, .medium))
                        .lineLimit(3).multilineTextAlignment(.leading)
                    Text(item.date, format: .dateTime.hour().minute())
                        .font(Typography.machine(TypeStyle.PillDetail.size)).foregroundStyle(Palette.textDim)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Jump to prompt")
            if !item.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { reuse(item.draft) } label: {
                    Image(systemName: "plus.bubble").frame(width: Size.control, height: Size.control)
                        .gramGlass(Circle())
                }
                .accessibilityLabel("Add to draft")
                .accessibilityIdentifier("chat-tools-reuse-" + item.id)
            }
        }
        .buttonStyle(.plain)
        .padding(Space.stackLarge)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: Space.stackLarge))
    }
}

private struct ChatToolsPanelChrome: ViewModifier {
    let isDocked: Bool
    let shape: RoundedRectangle

    func body(content: Content) -> some View {
        if isDocked {
            content
                .clipShape(shape)
                .overlay {
                    shape
                        .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
                        .allowsHitTesting(false)
                }
        } else {
            content.clipped()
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
