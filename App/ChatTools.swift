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

/// One per owner pane. Only explicit opens read from the machine. Switching tabs,
/// folding the phone and restoring the app never re-read a file.
@MainActor @Observable
final class ChatTools {
    var selection: ChatTool? {
        didSet { if let selection { lastSelection = selection } }
    }
    private(set) var lastSelection: ChatTool = .files
    var fileQuery = ""
    var promptQuery = ""
    private(set) var path: String?
    private(set) var failure: String?
    private(set) var loading = false
    private(set) var versions: [Version] = []
    var versionID: UUID?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var directory: String?

    struct Version: Identifiable {
        let id = UUID()
        let date = Date()
        let data: Data
    }

    func open(_ path: String, agent: AgentInfo?, client: HerdrClient) {
        request?.cancel()
        if self.path != path || directory != agent?.cwd {
            versions.removeAll()
            self.path = path
            directory = agent?.cwd
        }
        failure = nil
        versionID = nil
        guard let agent else {
            loading = false
            failure = "This agent is no longer available."
            return
        }
        loading = true
        request = Task { [weak self] in
            do {
                let data: Data
                #if DEBUG
                if ScreenshotMock.mode == .chatView, let fixture = ChatUXSmoke.file(path) {
                    data = fixture
                } else {
                    data = try await client.chatFile(path: path, agent: agent)
                }
                #else
                data = try await client.chatFile(path: path, agent: agent)
                #endif
                guard !Task.isCancelled, let self else { return }
                if versions.first?.data != data {
                    versions.insert(Version(data: data), at: 0)
                    var bytes = versions.reduce(0) { $0 + $1.data.count }
                    while versions.count > 16 || bytes > 32 * 1024 * 1024 {
                        bytes -= versions.removeLast().data.count
                    }
                }
                versionID = versions.first?.id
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
    let tools: ChatTools
    let model: ChatModel
    let client: HerdrClient
    let select: (ChatTool?) -> Void
    let open: (String) -> Void
    let jump: (String) -> Void
    let reuse: (String) -> Void
    @ViewBuilder let terminal: () -> Terminal

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(ChatTool.allCases, id: \.self) { tool in
                    let active = tools.selection == tool
                    Button { select(tool) } label: {
                        VStack(spacing: Space.stackTight) {
                            Image(systemName: tool.icon).font(.system(size: Size.icon))
                            Text(tool.rawValue).font(Typography.app(TypeStyle.MarkerPill.size, .medium))
                                .lineLimit(1).minimumScaleFactor(0.75)
                        }
                        .foregroundStyle(active ? Palette.text : Palette.textDim)
                        .frame(maxWidth: .infinity, minHeight: Size.topBar)
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("chat-tool-" + tool.rawValue.lowercased())
                }
                Button { select(nil) } label: {
                    Image(systemName: "xmark").frame(width: Size.topBarRow, height: Size.topBarRow)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close chat tools")
                .accessibilityIdentifier("chat-tools-close")
            }
            .buttonStyle(.plain)
            .background(Palette.surface)
            Divider()
            Group {
                switch tools.selection {
                case .terminal: terminal().background(Palette.groundMachine)
                case .preview: preview
                case .prompts, .files:
                    ChatToolHistory(tools: tools, model: model, client: client, open: open, jump: jump, reuse: reuse)
                case nil: EmptyView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Palette.text)
        .background(Palette.ground)
        .overlay(alignment: .leading) { Rectangle().fill(Palette.hairline).frame(width: Size.hairline) }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-tools-panel")
    }

    @ViewBuilder private var preview: some View {
        if let path = tools.path {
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
                    Button { open(path) } label: {
                        Image(systemName: "arrow.clockwise").frame(width: Size.topBarRow, height: Size.topBarRow)
                    }
                    .accessibilityLabel("Reload file").disabled(tools.loading)
                }
                .padding(.leading, Space.screenInset)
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
                Button("Browse conversation files") { select(.files) }.tint(Palette.brand)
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
    let open: (String) -> Void
    let jump: (String) -> Void
    let reuse: (String) -> Void

    @State private var files: [String] = []
    @State private var honoursOrigin: Bool?
    private var isFiles: Bool { tools.selection == .files }
    private var query: String { isFiles ? tools.fileQuery : tools.promptQuery }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.stackMedium) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.textDim)
                TextField(isFiles ? "Search files" : "Search prompts",
                          text: isFiles ? $tools.fileQuery : $tools.promptQuery)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("chat-tools-search")
                if !query.isEmpty {
                    Button {
                        if isFiles { tools.fileQuery = "" } else { tools.promptQuery = "" }
                    } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Palette.textDim) }
                    .accessibilityLabel("Clear search")
                }
            }
            .font(Typography.app(TypeStyle.Search.size))
            .padding(.horizontal, Space.screenInset)
            .frame(minHeight: Size.topBarRow)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if isFiles {
                        fileRows
                    } else if let honoursOrigin {
                        promptRows(honoursOrigin: honoursOrigin)
                    } else {
                        ProgressView().padding()
                    }
                    if model.hasOlder || model.olderFailed {
                        Button(model.olderFailed ? "Retry earlier messages" : "Load earlier messages") {
                            Task { _ = await model.loadOlder(client: client) }
                        }
                        .disabled(model.loadingOlder)
                        .frame(minHeight: Size.topBarRow)
                        .tint(Palette.brand)
                    }
                }
            }
            .id(isFiles)
            .scrollDismissesKeyboard(.interactively)
        }
        .task(id: isFiles ? model.turnsRevision : nil) {
            if isFiles {
                let paths = await Self.filePaths(model.turns)
                if !Task.isCancelled { files = paths }
            } else if honoursOrigin == nil {
                honoursOrigin = await client.advertisesTurnOrigin()
            }
        }
    }

    nonisolated private static func filePaths(_ turns: [TranscriptTurn]) async -> [String] {
        ChatFileLinks.paths(in: turns)
    }

    @ViewBuilder private var fileRows: some View {
        let matches = query.isEmpty ? files : files.filter { $0.localizedCaseInsensitiveContains(query) }
        if matches.isEmpty {
            ChatToolMessage(text: query.isEmpty ? "Files mentioned in this chat will appear here." : "No matching files.")
        }
        ForEach(matches, id: \.self) { path in
            Button { open(path) } label: {
                HStack(spacing: Space.stackLarge) {
                    Image(systemName: "doc").foregroundStyle(Palette.textDim)
                    VStack(alignment: .leading, spacing: Space.stackTight) {
                        let name = (path as NSString).lastPathComponent
                        Text(name).font(Typography.app(TypeStyle.PillName.size, .semibold))
                        if name != path {
                            Text((path as NSString).deletingLastPathComponent)
                                .font(Typography.app(TypeStyle.PillDetail.size)).foregroundStyle(Palette.textDim)
                        }
                    }
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").foregroundStyle(Palette.textDim)
                }
                .padding(.horizontal, Space.screenInset)
                .padding(.vertical, Space.stackMedium)
                .frame(minHeight: Size.disclosureRow)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(path)
            Divider()
        }
    }

    @ViewBuilder private func promptRows(honoursOrigin: Bool) -> some View {
        // Use the same origin and attachment rules as the history popover. Search and
        // reuse the entire prompt, not its 160-character display excerpt or upload envelope.
        let prompts = AgentPromptHistoryItem.extract(from: model.turns, honoursOrigin: honoursOrigin)
        let texts = Dictionary(uniqueKeysWithValues: model.turns.map {
            ($0.id, $0.attachmentPrompt?.caption ?? $0.promptText ?? "")
        })
        let matches = query.isEmpty ? prompts : prompts.filter {
            $0.excerpt.localizedCaseInsensitiveContains(query) || texts[$0.id]?.localizedCaseInsensitiveContains(query) == true
        }
        if matches.isEmpty {
            ChatToolMessage(text: query.isEmpty ? "No prompts in this conversation yet." : "No matching prompts.")
        }
        ForEach(matches) { item in
            HStack(spacing: Space.stackMedium) {
                Button { jump(item.id) } label: {
                    VStack(alignment: .leading, spacing: Space.stackSmall) {
                        Text(item.excerpt).font(Typography.app(TypeStyle.PillName.size, .medium)).lineLimit(3)
                        Text(Date(timeIntervalSince1970: Double(item.startMs) / 1000), format: .dateTime.month().day().hour().minute())
                            .font(Typography.app(TypeStyle.PillDetail.size)).foregroundStyle(Palette.textDim)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Jump to prompt")
                if let text = texts[item.id], !text.isEmpty {
                    Button { reuse(text) } label: {
                        Image(systemName: "plus.bubble").frame(width: Size.topBarRow, height: Size.topBarRow)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Add to draft")
                    .accessibilityIdentifier("chat-tools-reuse-" + item.id)
                }
            }
            .buttonStyle(.plain)
            .padding(.leading, Space.screenInset)
            .padding(.trailing, Space.stackMedium)
            .padding(.vertical, Space.stackLarge)
            Divider()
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
