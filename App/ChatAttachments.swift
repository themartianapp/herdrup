import HerdrKit
import ImageIO
import SwiftUI
import UIKit

/// In-memory thumbnail cache for sent chat attachment images so scrolling or re-rendering
/// does not flash placeholders once a Gram attachment has been decoded. Cleared by
/// `GramView.Downloads.invalidate()` on sign-out and account removal.
enum ChatAttachmentThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 128
        return c
    }()

    static func image(for id: String) -> UIImage? {
        cache.object(forKey: id as NSString)
    }

    static func store(_ image: UIImage, for id: String, epoch: Int) {
        guard GramView.Downloads.currentEpoch == epoch else { return }
        cache.setObject(image, forKey: id as NSString)
        if GramView.Downloads.currentEpoch != epoch {
            cache.removeObject(forKey: id as NSString)
        }
    }

    static func remove(for id: String) {
        cache.removeObject(forKey: id as NSString)
    }

    static func removeAll() {
        cache.removeAllObjects()
    }
}

/// Shared concurrency cap for unasked sent-attachment image thumbnail prefetches so
/// scrolling past many attachment bundles bounds in-flight downloads to the same policy
/// as Gram (`GramImagePreview.maxConcurrentPrefetches`).
private enum ChatAttachmentPrefetch {
    static let slots = AsyncSlots(limit: GramImagePreview.maxConcurrentPrefetches)
}

/// 7B sent attachments strip (owner pick 2026-12-20): right-aligned single row of square
/// image thumbnails and compact file tiles under the user bubble, capped at 3 visible items
/// (or fewer when needed to fit the bubble's width) plus a quiet "+N files" tile that expands
/// into a right-aligned wrapped grid (collapsible again). Every image and file opens through
/// the shared `GramDownloadStore` and `GramFileCache` path.
struct ChatAttachmentBundle: View {
    let files: [TranscriptAttachment]
    let client: HerdrClient
    let maxWidth: CGFloat
    var bundleID: String? = nil
    @State private var expanded = false
    @State private var downloadingID: String?
    @State private var progress: (received: Int, total: Int)?
    @State private var failure: String?
    @State private var preview: GramPreview?
    @State private var imageViewerSession: ChatImageViewerSession?
    @State private var openTask: Task<Void, Never>?

    @Environment(\.gramDownloads) private var downloads
    @Environment(\.chatTextScale) private var textScale
    @Environment(\.chatSearchQuery) private var searchQuery
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let collapsedLimit = 3

    private var isRegular: Bool { sizeClass == .regular }
    private var tileHeight: CGFloat { isRegular ? 68 : 58 }
    private var fileTileWidth: CGFloat { isRegular ? 132 : 108 }
    private var tileRadius: CGFloat { isRegular ? DesignTokens.Radius.selection : DesignTokens.Radius.tile }

    private var collapsedCount: Int {
        TranscriptAttachment.collapsedVisibleCount(
            for: files,
            maxWidth: Double(maxWidth),
            imageWidth: Double(tileHeight),
            fileWidth: Double(fileTileWidth),
            overflowWidth: Double(tileHeight),
            spacing: Double(DesignTokens.Space.stackSmall),
            limit: Self.collapsedLimit
        )
    }

    private var hasOverflow: Bool { files.count > collapsedCount }

    private var showingAll: Bool {
        expanded || (hasOverflow && !searchQuery.isEmpty
            && files.dropFirst(collapsedCount).contains { $0.name.localizedCaseInsensitiveContains(searchQuery) })
    }

    private var visibleFiles: ArraySlice<TranscriptAttachment> {
        showingAll ? files[...] : files.prefix(collapsedCount)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: DesignTokens.Space.stackSmall) {
            if showingAll {
                TrailingFlowLayout(spacing: DesignTokens.Space.stackSmall) {
                    ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                        attachmentTile(file, index: index)
                    }
                    if hasOverflow {
                        collapseTile
                    }
                }
            } else {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    ForEach(Array(visibleFiles.enumerated()), id: \.element.id) { index, file in
                        attachmentTile(file, index: index)
                    }
                    if hasOverflow {
                        overflowTile(remaining: files.count - collapsedCount)
                    }
                }
            }

            if let progress, progress.total > 0 {
                ProgressBar(
                    label: "Downloading attachment",
                    fraction: Double(progress.received) / Double(progress.total)
                )
                .frame(maxWidth: 200, alignment: .trailing)
            }
            if let failure {
                Text(failure)
                    .font(Typography.app(12 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityValue(hasOverflow ? (showingAll ? "Expanded" : "Collapsed") : "")
        .accessibilityIdentifier(bundleID.map { "chat-attachment-bundle-\($0)" } ?? "chat-attachment-bundle")
        .gramFileViewer($preview)
        .fullScreenCover(item: $imageViewerSession) { session in
            ChatImageViewer(items: session.items, initialIndex: session.initialIndex)
        }
        .onDisappear { openTask?.cancel() }
    }

    @ViewBuilder
    private func attachmentTile(_ file: TranscriptAttachment, index: Int) -> some View {
        if file.isImage {
            ChatAttachmentImageTile(
                file: file,
                client: client,
                downloads: downloads,
                size: tileHeight,
                fileTileWidth: fileTileWidth,
                cornerRadius: tileRadius,
                searchQuery: searchQuery,
                textScale: textScale,
                isDownloading: downloadingID == file.id,
                onTap: { openImage(file) }
            )
            .disabled(file.messageID == nil || downloadingID != nil)
            .accessibilityLabel(file.name)
            .accessibilityHint(file.messageID == nil ? "Upload not complete" : "Open attachment")
            .accessibilityIdentifier("chat-attachment-image-\(index)")
        } else {
            Button { openFile(file) } label: {
                ChatAttachmentFileTileLabel(
                    name: file.name,
                    width: fileTileWidth,
                    height: tileHeight,
                    cornerRadius: tileRadius,
                    searchQuery: searchQuery,
                    textScale: textScale,
                    isDisabled: file.messageID == nil,
                    isDownloading: downloadingID == file.id
                )
            }
            .buttonStyle(.plain)
            .disabled(file.messageID == nil || downloadingID != nil)
            .accessibilityLabel(file.name)
            .accessibilityHint(file.messageID == nil ? "Upload not complete" : "Open attachment")
            .accessibilityIdentifier("chat-attachment-file-\(index)")
        }
    }

    private func overflowTile(remaining: Int) -> some View {
        Button {
            withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                expanded = true
            }
        } label: {
            VStack(spacing: DesignTokens.Space.stackTight) {
                Text("+\(remaining)")
                    .font(Typography.machine(14 * textScale, .semibold))
                    .foregroundStyle(Palette.text)
                Text(remaining == 1 ? "file" : "files")
                    .font(Typography.app(10 * textScale))
                    .foregroundStyle(Palette.textDim)
            }
            .frame(width: tileHeight, height: tileHeight)
            .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: tileRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: tileRadius, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
            )
            .contentShape(RoundedRectangle(cornerRadius: tileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show \(remaining) more \(remaining == 1 ? "file" : "files")")
        .accessibilityIdentifier("chat-attachment-more")
    }

    private var collapseTile: some View {
        Button {
            withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                expanded = false
            }
        } label: {
            VStack(spacing: DesignTokens.Space.stackTight) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                Text("Less")
                    .font(Typography.app(10 * textScale))
                    .foregroundStyle(Palette.textDim)
            }
            .frame(width: tileHeight, height: tileHeight)
            .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: tileRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: tileRadius, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
            )
            .contentShape(RoundedRectangle(cornerRadius: tileRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show fewer attachments")
        .accessibilityIdentifier("chat-attachment-less")
    }

    private func openImage(_ tapped: TranscriptAttachment) {
        guard tapped.messageID != nil else { return }
        failure = nil
        let imageFiles = files.filter { $0.isImage && $0.messageID != nil }
        guard !imageFiles.isEmpty else { return }
        let items: [ChatImageViewerItem] = imageFiles.compactMap { file in
            guard let messageID = file.messageID else { return nil }
            return .gramAttachment(id: file.id, messageID: messageID, name: file.name, client: client)
        }
        let initialIndex = imageFiles.firstIndex(where: { $0.id == tapped.id }) ?? 0
        imageViewerSession = ChatImageViewerSession(items: items, initialIndex: initialIndex)
    }

    private func openFile(_ file: TranscriptAttachment) {
        guard let messageID = file.messageID, downloadingID == nil else { return }
        downloadingID = file.id
        progress = nil
        failure = nil
        openTask = Task { @MainActor in
            defer { downloadingID = nil; progress = nil }
            do {
                if let hit = await ChatGramAttachment.cachedOffMain(messageID) {
                    try Task.checkCancellation()
                    preview = try await Self.cachedPreview(hit)
                    return
                }
                let fetched = try await downloads.fetch(
                    id: messageID,
                    onProgress: { received, total in progress = (received, total) },
                    transfer: GramView.Downloads.transfer(messageID, client: client)
                )
                try Task.checkCancellation()
                if fetched.data.isEmpty, let cached = fetched.cached {
                    preview = try await Self.cachedPreview(cached)
                } else {
                    preview = try GramPreviewRouter.preview(data: fetched.data, name: fetched.name, mime: fetched.mime, cachedAt: fetched.cached?.url)
                }
            } catch is CancellationError {
            } catch {
                if GuestError.classify(error) == .forbidden {
                    failure = "This file is not shared with you."
                } else {
                    failure = "Couldn't open the file: \((error as? APIError)?.message ?? error.localizedDescription)"
                }
            }
        }
    }

    private static func cachedPreview(_ cached: CachedGramFile) async throws -> GramPreview {
        let data: Data?
        if GramPreviewRouter.needsBytes(name: cached.name, mime: cached.mime) {
            data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: cached.url, options: .mappedIfSafe)
            }.value
            try Task.checkCancellation()
        } else {
            data = nil
        }
        return try GramPreviewRouter.preview(data: data, name: cached.name, mime: cached.mime, cachedAt: cached.url)
    }
}

// MARK: - Image Thumbnail Tile

private struct ChatAttachmentImageTile: View {
    let file: TranscriptAttachment
    let client: HerdrClient
    let downloads: GramDownloadStore
    let size: CGFloat
    let fileTileWidth: CGFloat
    let cornerRadius: CGFloat
    let searchQuery: String
    let textScale: CGFloat
    let isDownloading: Bool
    let onTap: () -> Void

    @State private var thumbnail: UIImage?
    @State private var skippedPrefetch = false
    @State private var failed = false

    private var matchesSearch: Bool {
        !searchQuery.isEmpty && file.name.localizedCaseInsensitiveContains(searchQuery)
    }

    var body: some View {
        Button(action: onTap) {
            if failed {
                ChatAttachmentFileTileLabel(
                    name: file.name,
                    width: fileTileWidth,
                    height: size,
                    cornerRadius: cornerRadius,
                    searchQuery: searchQuery,
                    textScale: textScale,
                    isDisabled: file.messageID == nil,
                    isDownloading: isDownloading
                )
            } else {
                ZStack(alignment: .bottom) {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .frame(width: size, height: size)
                            .clipped()
                    } else {
                        ZStack {
                            Palette.surface
                            if file.messageID == nil || skippedPrefetch {
                                Image(systemName: "photo")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Palette.textFaint)
                            } else {
                                Spinner(label: "Loading thumbnail")
                            }
                        }
                        .frame(width: size, height: size)
                    }

                    if matchesSearch {
                        Text(ChatSearch.highlighted(file.name, query: searchQuery))
                            .font(Typography.app(10 * textScale, .medium))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity)
                            .background(Palette.groundMachine.opacity(0.85))
                    }
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                )
                .opacity(file.messageID == nil ? 0.55 : 1)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .task(id: file.messageID) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        guard let messageID = file.messageID else { return }
        var retries = 0
        while !Task.isCancelled {
            do {
                return try await fetchThumbnail(messageID)
            } catch GramError.fileTooLarge, is CancellationError {
                // A cancelled shared download also wakes waiters whose own task is still live.
                if !Task.isCancelled { skippedPrefetch = true }
                return
            } catch {
                guard !Task.isCancelled else { return }
                guard let delay = GramImagePreview.prefetchRetryDelay(after: error, retries: retries) else {
                    failed = true
                    return
                }
                retries += 1
                try? await Task.sleep(for: delay)
            }
        }
    }

    private func fetchThumbnail(_ messageID: String) async throws {
        if let cached = ChatAttachmentThumbnailCache.image(for: messageID) {
            thumbnail = cached
            return
        }
        let epoch = GramView.Downloads.currentEpoch
        let maxPx = Int(size * 3)
        if let hit = await ChatGramAttachment.cachedOffMain(messageID),
           let decoded = await Self.decodeThumbnail(url: hit.url, maxPixelSize: maxPx) {
            try Task.checkCancellation()
            ChatAttachmentThumbnailCache.store(decoded, for: messageID, epoch: epoch)
            thumbnail = decoded
            return
        }
        try await ChatAttachmentPrefetch.slots.acquire()
        defer { ChatAttachmentPrefetch.slots.release() }

        if let cached = ChatAttachmentThumbnailCache.image(for: messageID) {
            thumbnail = cached
            return
        }
        if let hit = await ChatGramAttachment.cachedOffMain(messageID),
           let decoded = await Self.decodeThumbnail(url: hit.url, maxPixelSize: maxPx) {
            try Task.checkCancellation()
            ChatAttachmentThumbnailCache.store(decoded, for: messageID, epoch: epoch)
            thumbnail = decoded
            return
        }
        let maxPrefetchBytes = Int(GramImagePreview.maxPrefetchBytes)
        let fetched = try await downloads.fetch(
            id: messageID,
            maxBytes: maxPrefetchBytes,
            transfer: GramView.Downloads.transfer(
                messageID,
                client: client,
                maxBytes: maxPrefetchBytes
            )
        )
        try Task.checkCancellation()
        let decoded: UIImage?
        if let cached = fetched.cached {
            decoded = await Self.decodeThumbnail(url: cached.url, maxPixelSize: maxPx)
        } else {
            decoded = await Self.decodeThumbnail(data: fetched.data, maxPixelSize: maxPx)
        }
        guard let decoded else { throw GramError.invalidFileData }
        ChatAttachmentThumbnailCache.store(decoded, for: messageID, epoch: epoch)
        thumbnail = decoded
    }

    private static func decodeThumbnail(url: URL, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return UIImage(contentsOfFile: url.path)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return UIImage(contentsOfFile: url.path)
        }.value
    }

    private static func decodeThumbnail(data: Data, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return UIImage(data: data)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return UIImage(data: data)
        }.value
    }
}

// MARK: - Compact Neutral File Tile

private struct ChatAttachmentFileTileLabel: View {
    let name: String
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let searchQuery: String
    let textScale: CGFloat
    let isDisabled: Bool
    let isDownloading: Bool

    private var extensionBadge: String {
        let ext = URL(fileURLWithPath: name).pathExtension.uppercased()
        if ext.isEmpty { return "FILE" }
        return String(ext.prefix(5))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            HStack(spacing: DesignTokens.Space.stackSmall) {
                Text(extensionBadge)
                    .font(Typography.machine(9.5 * textScale, .semibold))
                    .foregroundStyle(Palette.textDim)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.badgeSquare, style: .continuous)
                            .strokeBorder(Palette.hairlineQuiet, lineWidth: DesignTokens.Size.hairline)
                    )
                Spacer(minLength: 0)
                if isDownloading {
                    Spinner()
                }
            }
            Spacer(minLength: 0)
            Text(ChatSearch.highlighted(name, query: searchQuery))
                .font(Typography.app(12 * textScale, .medium))
                .foregroundStyle(isDisabled ? Palette.textFaint : Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, DesignTokens.Space.stackMedium)
        .padding(.vertical, DesignTokens.Space.stackSmall)
        .frame(width: width, height: height, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
        )
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - Right-Aligned Wrapped Grid Layout

private struct TrailingFlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews)
        let totalHeight = rows.reduce(CGFloat(0)) { acc, row in
            acc + row.height
        } + CGFloat(max(rows.count - 1, 0)) * spacing
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: min(width, maxWidth), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = computeRows(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x = bounds.maxX - row.width
            for item in row.items {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) * 0.5),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct RowItem {
        let subview: LayoutSubview
        let size: CGSize
    }

    private struct Row {
        var items: [RowItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func computeRows(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty && needed > maxWidth {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.items.append(RowItem(subview: subview, size: size))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}
