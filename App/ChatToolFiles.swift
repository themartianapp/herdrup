import HerdrKit
import SwiftUI
import UIKit

private typealias FilesSpace = DesignTokens.Space
private typealias FilesSize = DesignTokens.Size
private typealias FilesRadius = DesignTokens.Radius
private typealias FilesText = DesignTokens.Text

/// Lists actual Gram attachments exchanged with `agent` on the connected machine.
///
/// Reuses `GramInbox` paging, `GramDownloadStore` single-flight transfers, `GramFileCache`
/// on-disk caching, and `GramThumbnails` downsampling. Never marks messages read, never
/// reads transcript-scraped paths, and isolates both agent and host identity.
struct ChatToolFiles: View {
    let client: HerdrClient
    let agent: AgentInfo?
    var isGuest: Bool = false
    @Binding var query: String
    @Binding var viewMode: ChatFilesViewMode
    let open: (GramMessage) -> Void

    private struct Scope: Hashable {
        let client: ObjectIdentifier
        let agentID: String?
        let name: String?
        let machineID: String?
        let isGuest: Bool
    }

    var body: some View {
        // A cancelled request from the old scope cannot hold the new list's loading flag.
        ChatToolFileList(client: client, agent: agent, isGuest: isGuest, query: $query, viewMode: $viewMode, open: open)
            .id(Scope(client: ObjectIdentifier(client), agentID: agent?.id, name: agent?.name, machineID: agent?.machineID, isGuest: isGuest))
    }
}

@MainActor enum ChatGramAttachment {
    nonisolated static func cachedOffMain(_ id: String) async -> CachedGramFile? {
        await Task.detached(priority: .userInitiated) { GramView.Downloads.cached(id: id) }.value
    }

    /// Loads `message`'s attachment bytes from `GramFileCache` when already on disk, or
    /// streams once to disk via `gramDownloadFile` and memory-maps the cached file.
    static func data(
        _ message: GramMessage,
        client: HerdrClient,
        downloads: GramDownloadStore,
        isGuest: Bool = false,
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async throws -> Data {
        guard let file = message.file else { throw GramError.invalidFileData }
        if let cached = await cachedOffMain(message.id) {
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: cached.url, options: .mappedIfSafe)
            }.value
        }
        let fetched = try await downloads.fetch(
            id: message.id,
            expectedBytes: Int(file.size),
            onProgress: onProgress,
            transfer: transfer(message.id, client: client, expectedSize: file.size, isGuest: isGuest)
        )
        if !fetched.data.isEmpty {
            return fetched.data
        }
        if let cached = fetched.cached {
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: cached.url, options: .mappedIfSafe)
            }.value
        }
        return fetched.data
    }

    /// Resolves `message`'s attachment to a local file URL in `GramFileCache` (streaming
    /// to disk once if needed, never holding large audio/video payloads in memory).
    static func cachedFile(
        _ message: GramMessage,
        client: HerdrClient,
        downloads: GramDownloadStore,
        isGuest: Bool = false,
        onProgress: (@MainActor (Int, Int) -> Void)? = nil
    ) async throws -> URL {
        guard let file = message.file else { throw GramError.invalidFileData }
        if let cached = await cachedOffMain(message.id) {
            return cached.url
        }
        let fetched = try await downloads.fetch(
            id: message.id,
            expectedBytes: Int(file.size),
            onProgress: onProgress,
            transfer: transfer(message.id, client: client, expectedSize: file.size, isGuest: isGuest)
        )
        if let url = fetched.cached?.url {
            return url
        }
        guard !fetched.data.isEmpty else {
            throw CancellationError()
        }
        return try GramPreviewRouter.preview(data: fetched.data, name: file.name, mime: file.mime, cachedAt: nil).fileURL
    }

    static func transfer(_ id: String, client: HerdrClient, expectedSize: UInt64? = nil, isGuest: Bool = false) -> GramDownloadStore.Transfer {
        return { report in
            let epoch = GramView.Downloads.currentEpoch
            let tempURL = GramView.Downloads.makeStagingURL()
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let (name, mime, size) = try await client.gramDownloadFile(
                id: id,
                to: tempURL,
                expectedSize: expectedSize,
                isGuest: isGuest,
                onProgress: { received, _ in report(received) }
            )
            try Task.checkCancellation()
            let cached = await Task.detached(priority: .userInitiated) {
                GramView.Downloads.store(movingFile: tempURL, id: id, name: name, mime: mime, epoch: epoch)
            }.value
            if let cached {
                return (name, mime, Data(), cached)
            }
            guard GramView.Downloads.currentEpoch == epoch else {
                throw CancellationError()
            }
            if size == 0 {
                return (name, mime, Data(), nil)
            }
            let data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: tempURL, options: .mappedIfSafe)
            }.value
            return (name, mime, data, nil)
        }
    }

}

private struct ChatToolFileList: View {
    let client: HerdrClient
    let agent: AgentInfo?
    let isGuest: Bool
    @Binding var query: String
    @Binding var viewMode: ChatFilesViewMode
    let open: (GramMessage) -> Void
    @Environment(\.gramDownloads) private var downloads
    @State private var inbox = GramInbox()
    @State private var loadingInitial = false
    @State private var loadingOlder = false
    @State private var loadError: String?
    @State private var pageError: String?
    @State private var prefetchSlots = AsyncSlots(limit: GramImagePreview.maxConcurrentPrefetches)
    private static let pageSize = 100
    private static let initialTargetCount = 12
    private static let maxInitialPages = 5
    private static let maxSearchPages = 20

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var matches: [GramMessage] {
        GramAgentFiles.filter(inbox.messages, for: agent, query: query)
    }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            content
        }
        .background(Palette.ground)
        .task {
            if agent != nil { await loadInitial() }
        }
        .task(id: inbox.hasLoaded && !loadingInitial ? trimmedQuery : "") {
            guard inbox.hasLoaded, !loadingInitial, !trimmedQuery.isEmpty else { return }
            await searchOlderPagesIfNeeded()
        }
    }

    @FocusState private var focused: Bool

    private var searchBar: some View {
        HStack(spacing: FilesSpace.stackSmall) {
            InlineSearchField(placeholder: "Search files…", text: $query, focus: $focused, identifierPrefix: "chat-tools-files")
            HStack(spacing: 2) {
                ForEach(ChatFilesViewMode.allCases, id: \.self) { mode in
                    let active = viewMode == mode
                    Button { viewMode = mode } label: {
                        Text(mode.rawValue)
                            .font(Typography.app(FilesText.CardSubtitle.size, .medium))
                            .foregroundStyle(active ? Palette.text : Palette.textDim)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(active ? Palette.surfaceRaised : .clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("chat-tools-files-view-" + mode.rawValue.lowercased())
                }
            }
            .buttonStyle(.plain)
            .padding(2)
            .background(Palette.groundMachine, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Palette.hairlineQuiet, lineWidth: FilesSize.hairline)
            )
        }
        .padding(.horizontal, FilesSpace.stackLarge)
        .padding(.vertical, FilesSpace.stackMedium)
    }

    private static let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    @ViewBuilder private var content: some View {
        if agent == nil {
            emptyState("No agent selected.")
        } else if loadingInitial && !inbox.hasLoaded {
            VStack(spacing: FilesSpace.stackMedium) {
                ProgressView()
                Text("Loading files…")
                    .font(Typography.app(FilesText.PillDetail.size))
                    .foregroundStyle(Palette.textDim)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(FilesSpace.screenInset)
        } else if let loadError, !inbox.hasLoaded {
            VStack(spacing: FilesSpace.stackLarge) {
                Text(loadError)
                    .font(Typography.app(FilesText.PillDetail.size))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                glassActionPill("Retry") {
                    Task { await loadInitial() }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(FilesSpace.screenInset)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    if matches.isEmpty {
                        emptyState(
                            trimmedQuery.isEmpty
                                ? "Files sent to or from this agent will appear here."
                                : (loadingOlder ? "Searching older files…" : "No matching files.")
                        )
                    } else if viewMode == .grid {
                        LazyVGrid(columns: Self.gridColumns, spacing: 10) {
                            ForEach(matches) { message in
                                if let file = message.file {
                                    ChatToolFileItem(
                                        message: message,
                                        file: file,
                                        viewMode: .grid,
                                        client: client,
                                        isGuest: isGuest,
                                        downloads: downloads,
                                        prefetchSlots: prefetchSlots,
                                        open: { open(message) }
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, FilesSpace.stackLarge)
                        .padding(.top, 4)
                        .padding(.bottom, 14)
                        .accessibilityIdentifier("chat-tools-files-grid")
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { message in
                                if let file = message.file {
                                    ChatToolFileItem(
                                        message: message,
                                        file: file,
                                        viewMode: .list,
                                        client: client,
                                        isGuest: isGuest,
                                        downloads: downloads,
                                        prefetchSlots: prefetchSlots,
                                        open: { open(message) }
                                    )
                                    Rectangle()
                                        .fill(Palette.hairlineQuiet)
                                        .frame(height: FilesSize.hairline)
                                        .padding(.horizontal, FilesSpace.stackLarge)
                                }
                            }
                        }
                        .padding(.bottom, 14)
                        .accessibilityIdentifier("chat-tools-files-list")
                    }
                    footer
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await loadInitial()
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if loadingOlder {
            HStack(spacing: FilesSpace.stackMedium) {
                ProgressView()
                Text(trimmedQuery.isEmpty ? "Loading older files…" : "Searching older files…")
                    .font(Typography.app(FilesText.PillDetail.size))
                    .foregroundStyle(Palette.textDim)
            }
            .frame(maxWidth: .infinity, minHeight: FilesSize.topBarRow)
            .padding(.vertical, FilesSpace.stackMedium)
        } else if let pageError {
            VStack(spacing: FilesSpace.stackSmall) {
                Text(pageError)
                    .font(Typography.app(FilesText.PillDetail.size))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                glassActionPill("Retry older files") {
                    Task { _ = await loadOlderPage() }
                }
            }
            .padding(FilesSpace.screenInset)
        } else if inbox.hasMore {
            glassActionPill(trimmedQuery.isEmpty ? "Load older files" : "Search older files") {
                Task {
                    if trimmedQuery.isEmpty {
                        _ = await loadOlderPage()
                    } else {
                        await searchOlderPagesIfNeeded()
                    }
                }
            }
            .padding(.vertical, FilesSpace.stackLarge)
        }
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(FilesText.Empty.size))
            .foregroundStyle(Palette.textDim)
            .multilineTextAlignment(.center)
            .padding(FilesSpace.screenInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func glassActionPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(Typography.app(FilesText.PillName.size, .medium))
                .foregroundStyle(Palette.brand)
                .padding(.horizontal, FilesSpace.screenInset)
                .frame(minHeight: FilesSize.control)
                .gramGlass(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Paging

    private func fetchPage(beforeID: String? = nil) async throws -> GramListAnswer {
        if isGuest {
            let page = try await client.guestGramList(limit: Self.pageSize, beforeID: beforeID)
            let agentName = agent?.name ?? ""
            let messages = page.messages.map { $0.gramMessage(agent: agentName) }
            return GramListAnswer(messages: messages, digest: nil, storeID: nil, hasMore: page.hasMore)
        }
        return try await client.gramList(limit: Self.pageSize, beforeID: beforeID)
    }

    private func loadInitial() async {
        guard !loadingInitial else { return }
        loadingInitial = true
        loadError = nil
        pageError = nil
        defer { loadingInitial = false }

        do {
            let answer = try await fetchPage()
            guard !Task.isCancelled else { return }
            inbox.apply(answer)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            loadError = (error as? APIError)?.message ?? error.localizedDescription
            return
        }

        // Pull a bounded number of older pages when the newest page has few attachments
        // for this agent (the store mixes all agents and text-only Grams).
        var pagesFetched = 1
        while !Task.isCancelled,
              inbox.nextCursor != nil,
              matches.count < Self.initialTargetCount,
              pagesFetched < Self.maxInitialPages
        {
            guard await loadOlderPage() else { break }
            pagesFetched += 1
        }
    }

    private func searchOlderPagesIfNeeded() async {
        var pagesFetched = 0
        while !Task.isCancelled,
              !trimmedQuery.isEmpty,
              inbox.nextCursor != nil,
              pagesFetched < Self.maxSearchPages
        {
            guard await loadOlderPage() else { break }
            pagesFetched += 1
        }
    }

    @discardableResult
    private func loadOlderPage() async -> Bool {
        guard !loadingOlder, let cursor = inbox.nextCursor else { return false }
        loadingOlder = true
        pageError = nil
        defer { loadingOlder = false }

        let generation = inbox.generation
        do {
            let answer = try await fetchPage(beforeID: cursor)
            guard !Task.isCancelled else { return false }
            return inbox.appendPage(answer, generation: generation)
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled else { return false }
            pageError = (error as? APIError)?.message ?? error.localizedDescription
            return false
        }
    }

}

// MARK: - Grid tile & List row (5C)

private struct ChatToolFileItem: View {
    let message: GramMessage
    let file: GramFile
    let viewMode: ChatFilesViewMode
    let client: HerdrClient
    let isGuest: Bool
    let downloads: GramDownloadStore
    let prefetchSlots: AsyncSlots
    let open: () -> Void

    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: UIImage?
    @State private var snippet: String?

    private var previewKind: GramAgentFiles.PreviewKind {
        GramAgentFiles.previewKind(for: file)
    }

    private var typeLabel: String {
        GramAgentFiles.fileTypeLabel(for: file)
    }

    private var shortBadge: String {
        let ext = ChatPreviewKind.fileExtension(for: file.name)
        if !ext.isEmpty && ext.count <= 4 { return ext.uppercased() }
        return String(typeLabel.prefix(4)).uppercased()
    }

    private var formattedDate: String {
        message.createdAt.formatted(date: .abbreviated, time: .shortened)
    }

    private var metadataLine: String {
        let base = "\(typeLabel) · \(file.displaySize) · \(formattedDate)"
        return message.isFromAgent ? base : "\(base) · You"
    }

    private var gridSubtitle: String {
        "\(typeLabel) · \(file.displaySize)"
    }

    private var fallbackCaption: String? {
        let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        Button(action: open) {
            if viewMode == .grid {
                gridTile
            } else {
                listRow
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(file.name)
        .accessibilityValue(metadataLine)
        .accessibilityHint("Open file in preview")
        .task(id: "\(message.id)-\(viewMode.rawValue)") {
            await loadLazyPreview()
        }
    }

    /// 5C neutral preview tile: 1pt hairline border, 82pt groundMachine preview box, filename + type/size.
    private var gridTile: some View {
        let shape = RoundedRectangle(cornerRadius: FilesRadius.card, style: .continuous)
        let shownThumbnail = thumbnail ?? GramThumbnails.cached(id: message.id)
        return VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Palette.groundMachine
                if let shownThumbnail {
                    Image(uiImage: shownThumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: 82)
                        .clipped()
                } else if let previewText = snippet ?? (previewKind == .text ? fallbackCaption : nil) {
                    Text(previewText)
                        .font(Typography.machine(10.5))
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(8)
                } else {
                    Image(systemName: symbolName)
                        .font(.system(size: 20, weight: .regular))
                        .foregroundStyle(Palette.textFaint)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 82)
            .clipped()
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: FilesSpace.stackTight) {
                Text(file.name)
                    .font(Typography.app(FilesText.PillDetail.size, .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(gridSubtitle)
                    .font(Typography.machine(FilesText.CardSubtitle.size))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Palette.surfaceRaised, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: FilesSize.hairline))
        .contentShape(shape)
    }

    /// 5C compact list row: 28x28 rounded badge, filename, and metadata subtitle.
    private var listRow: some View {
        let badgeShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let shownThumbnail = thumbnail ?? GramThumbnails.cached(id: message.id)
        return HStack(spacing: 10) {
            Group {
                if let shownThumbnail {
                    Image(uiImage: shownThumbnail)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Palette.groundMachine
                        Text(shortBadge)
                            .font(Typography.machine(9.5, .semibold))
                            .foregroundStyle(Palette.textDim)
                            .lineLimit(1)
                    }
                }
            }
            .frame(width: 28, height: 28)
            .clipShape(badgeShape)
            .overlay(badgeShape.strokeBorder(Palette.hairlineQuiet, lineWidth: FilesSize.hairline))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: FilesSpace.stackTight) {
                Text(file.name)
                    .font(Typography.app(FilesText.PillDetail.size, .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(metadataLine)
                    .font(Typography.machine(FilesText.CardSubtitle.size))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, FilesSpace.stackLarge)
        .padding(.vertical, 10)
        .frame(minHeight: FilesSize.disclosureRow, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var symbolName: String {
        let mime = file.mime.lowercased()
        if file.isImage { return "photo" }
        if mime.hasPrefix("video/") { return "film" }
        if mime.hasPrefix("audio/") { return "waveform" }
        if mime.contains("zip") || mime.contains("tar") || mime.contains("gzip") { return "archivebox" }
        if previewKind == .text { return "doc.text" }
        return "doc"
    }

    private func loadLazyPreview() async {
        switch previewKind {
        case .metadata:
            return
        case .image:
            if let hit = GramThumbnails.cached(id: message.id) {
                thumbnail = hit
                return
            }
            guard let cached = await ensureCachedForPrefetch() else { return }
            guard !Task.isCancelled else { return }
            let spec = viewMode == .grid
                ? CGSize(width: 180, height: 82)
                : CGSize(width: FilesSize.avatarSidebar, height: FilesSize.avatarSidebar)
            let decoded = await GramThumbnails.load(
                id: message.id,
                url: cached.url,
                spec: spec,
                scale: displayScale
            )
            if !Task.isCancelled { thumbnail = decoded }
        case .text:
            if let hit = ChatToolFileSnippets.cached(id: message.id) {
                snippet = hit
                return
            }
            let extracted: String?
            if let cached = await ChatGramAttachment.cachedOffMain(message.id) {
                extracted = await Self.extractSnippetOffMain(from: cached.url)
            } else if let fetchedData = await fetchBytesForPrefetch() {
                extracted = await Task.detached(priority: .userInitiated) {
                    GramAgentFiles.textSnippet(from: fetchedData)
                }.value
            } else {
                extracted = nil
            }
            guard !Task.isCancelled, let extracted else { return }
            ChatToolFileSnippets.store(extracted, id: message.id)
            snippet = extracted
        }
    }

    private func ensureCachedForPrefetch() async -> CachedGramFile? {
        if let hit = await ChatGramAttachment.cachedOffMain(message.id) { return hit }
        do {
            try await prefetchSlots.acquire()
        } catch {
            return nil
        }
        defer { prefetchSlots.release() }
        if let hit = await ChatGramAttachment.cachedOffMain(message.id) { return hit }
        guard let fetched = try? await downloads.fetch(id: message.id, transfer: ChatGramAttachment.transfer(message.id, client: client, expectedSize: file.size, isGuest: isGuest)) else {
            return nil
        }
        return fetched.cached
    }

    private func fetchBytesForPrefetch() async -> Data? {
        do {
            try await prefetchSlots.acquire()
        } catch {
            return nil
        }
        defer { prefetchSlots.release() }
        if let hit = await ChatGramAttachment.cachedOffMain(message.id) {
            return await Self.readPrefixOffMain(from: hit.url)
        }
        guard let fetched = try? await downloads.fetch(id: message.id, transfer: ChatGramAttachment.transfer(message.id, client: client, expectedSize: file.size, isGuest: isGuest)) else {
            return nil
        }
        if !fetched.data.isEmpty { return fetched.data }
        if let cached = fetched.cached { return await Self.readPrefixOffMain(from: cached.url) }
        return nil
    }

    nonisolated private static func readPrefixOffMain(from url: URL) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            return try? handle.read(upToCount: GramAgentFiles.maxSnippetInspectBytes)
        }.value
    }

    nonisolated private static func extractSnippetOffMain(from url: URL) async -> String? {
        guard let prefix = await readPrefixOffMain(from: url) else { return nil }
        return GramAgentFiles.textSnippet(from: prefix)
    }
}

// MARK: - Bounded in-memory text snippet cache

private enum ChatToolFileSnippets {
    private static let lock = NSLock()
    private static var epoch = -1
    private static let cache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 128
        cache.totalCostLimit = 256 * 1024
        return cache
    }()

    static func cached(id: String) -> String? {
        syncEpoch()
        return cache.object(forKey: id as NSString) as String?
    }

    static func store(_ value: String, id: String) {
        let current = GramView.Downloads.currentEpoch
        syncEpoch(expected: current)
        guard GramView.Downloads.currentEpoch == current else { return }
        cache.setObject(value as NSString, forKey: id as NSString, cost: value.utf8.count)
    }

    private static func syncEpoch(expected: Int? = nil) {
        let current = expected ?? GramView.Downloads.currentEpoch
        lock.withLock {
            if epoch != current {
                cache.removeAllObjects()
                epoch = current
            }
        }
    }
}
