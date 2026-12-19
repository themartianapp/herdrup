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
        ChatToolFileList(client: client, agent: agent, isGuest: isGuest, query: $query, open: open)
            .id(Scope(client: ObjectIdentifier(client), agentID: agent?.id, name: agent?.name, machineID: agent?.machineID, isGuest: isGuest))
    }
}

@MainActor enum ChatGramAttachment {
    nonisolated static func cachedOffMain(_ id: String) async -> CachedGramFile? {
        await Task.detached(priority: .userInitiated) { GramView.Downloads.cached(id: id) }.value
    }

    /// Loads `message`'s attachment bytes from `GramFileCache` when already on disk, or
    /// downloads once via `gram.get_file` (or `gram.get_file_chunk` for guests) and stores
    /// in the shared download cache.
    static func data(_ message: GramMessage, client: HerdrClient, downloads: GramDownloadStore, isGuest: Bool = false) async throws -> Data {
        guard let file = message.file else { throw GramError.invalidFileData }
        if let cached = await cachedOffMain(message.id) {
            return try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: cached.url, options: .mappedIfSafe)
            }.value
        }
        return try await downloads.fetch(id: message.id, transfer: transfer(message.id, client: client, expectedSize: file.size, isGuest: isGuest)).data
    }

    /// Resolves `message`'s attachment to a local file URL in `GramFileCache` (downloading
    /// once if needed, or falling back to a temp preview file if caching failed). Avoids
    /// loading already-cached audio/video bytes into memory on the main actor.
    static func cachedFile(_ message: GramMessage, client: HerdrClient, downloads: GramDownloadStore, isGuest: Bool = false) async throws -> URL {
        guard let file = message.file else { throw GramError.invalidFileData }
        if let cached = await cachedOffMain(message.id) {
            return cached.url
        }
        let fetched = try await downloads.fetch(id: message.id, transfer: transfer(message.id, client: client, expectedSize: file.size, isGuest: isGuest))
        if let url = fetched.cached?.url {
            return url
        }
        return try GramPreviewRouter.preview(data: fetched.data, name: file.name, mime: file.mime, cachedAt: nil).fileURL
    }

    static func transfer(_ id: String, client: HerdrClient, expectedSize: UInt64? = nil, isGuest: Bool = false) -> GramDownloadStore.Transfer {
        return { report in
            let epoch = GramView.Downloads.currentEpoch
            let (name, mime, data): (String, String, Data)
            if isGuest {
                (name, mime, data) = try await client.gramGetFileChunked(
                    id: id, expectedSize: expectedSize, onProgress: { received, _ in report(received) })
            } else {
                (name, mime, data) = try await client.gramGetFile(id: id, onBytesReceived: report)
            }
            try Task.checkCancellation()
            let cached = await Task.detached(priority: .userInitiated) {
                GramView.Downloads.store(data, id: id, name: name, mime: mime, epoch: epoch)
            }.value
            return (name, mime, data, cached)
        }
    }

}

private struct ChatToolFileList: View {
    let client: HerdrClient
    let agent: AgentInfo?
    let isGuest: Bool
    @Binding var query: String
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
        InlineSearchField(placeholder: "Search files", text: $query, focus: $focused, identifierPrefix: "chat-tools-files")
        .padding(.horizontal, FilesSpace.screenInset)
        .padding(.vertical, FilesSpace.stackMedium)
    }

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
                LazyVStack(spacing: 0) {
                    if matches.isEmpty {
                        emptyState(
                            trimmedQuery.isEmpty
                                ? "Files sent to or from this agent will appear here."
                                : (loadingOlder ? "Searching older files…" : "No matching files.")
                        )
                    } else {
                        ForEach(matches) { message in
                            if let file = message.file {
                                ChatToolFileRow(
                                    message: message,
                                    file: file,
                                    client: client,
                                    isGuest: isGuest,
                                    downloads: downloads,
                                    prefetchSlots: prefetchSlots,
                                    open: { open(message) }
                                )
                                Divider()
                            }
                        }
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

// MARK: - Row

private struct ChatToolFileRow: View {
    let message: GramMessage
    let file: GramFile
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

    private var formattedDate: String {
        message.createdAt.formatted(date: .abbreviated, time: .shortened)
    }

    private var metadataLine: String {
        let base = "\(typeLabel) · \(file.displaySize) · \(formattedDate)"
        return message.isFromAgent ? base : "\(base) · You"
    }

    private var fallbackCaption: String? {
        let trimmed = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: FilesSpace.avatarGap) {
                leadingPreview
                VStack(alignment: .leading, spacing: FilesSpace.stackTight) {
                    Text(file.name)
                        .font(Typography.app(FilesText.PillName.size, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .multilineTextAlignment(.leading)

                    if let secondary = snippet ?? fallbackCaption {
                        Text(secondary)
                            .font(Typography.app(FilesText.PillDetail.size))
                            .foregroundStyle(Palette.textDim)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.leading)
                    }

                    Text(metadataLine)
                        .font(Typography.machine(FilesText.CardSubtitle.size))
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.system(size: FilesText.MarkerPill.size, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
                    .padding(.top, FilesSpace.stackTight)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, FilesSpace.screenInset)
            .padding(.vertical, FilesSpace.stackLarge)
            .frame(minHeight: FilesSize.disclosureRow, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(file.name)
        .accessibilityValue(metadataLine)
        .accessibilityHint("Open file in preview")
        .task(id: message.id) {
            await loadLazyPreview()
        }
    }

    @ViewBuilder private var leadingPreview: some View {
        let shape = RoundedRectangle(cornerRadius: FilesRadius.tile, style: .continuous)
        let shownThumbnail = thumbnail ?? GramThumbnails.cached(id: message.id)
        Group {
            if let shownThumbnail {
                Image(uiImage: shownThumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Palette.surface
                    Image(systemName: symbolName)
                        .font(.system(size: FilesSize.icon))
                        .foregroundStyle(Palette.textDim)
                }
            }
        }
        .frame(width: FilesSize.avatarSidebar, height: FilesSize.avatarSidebar)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: FilesSize.hairline))
        .accessibilityHidden(true)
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
            let spec = CGSize(width: FilesSize.avatarSidebar, height: FilesSize.avatarSidebar)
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
        return fetched.data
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
