import HerdrKit
import ImageIO
import SwiftUI
import UIKit

/// Context passed through SwiftUI's environment ONLY on assistant `Reply` rows in `ChatView`
/// so `.image(path:alt:)` blocks know which connection and conversation to fetch from.
/// Absent on thoughts, notes, ask context, relays, and Gram bubbles.
struct ChatReplyImageContext: Equatable, Sendable {
    let client: HerdrClient
    let target: String
    let topic: String?
    let subagent: String?
    let review: String?
    let replyID: String
    /// `nil` while capabilities are still being probed; `true` when the server advertises
    /// `transcript_images`; `false` on older daemons.
    let supported: Bool?

    static func == (lhs: ChatReplyImageContext, rhs: ChatReplyImageContext) -> Bool {
        lhs.client === rhs.client
            && lhs.target == rhs.target
            && lhs.topic == rhs.topic
            && lhs.subagent == rhs.subagent
            && lhs.review == rhs.review
            && lhs.replyID == rhs.replyID
            && lhs.supported == rhs.supported
    }
}

private struct ChatReplyImageContextKey: EnvironmentKey {
    static let defaultValue: ChatReplyImageContext? = nil
}

extension EnvironmentValues {
    var chatReplyImageContext: ChatReplyImageContext? {
        get { self[ChatReplyImageContextKey.self] }
        set { self[ChatReplyImageContextKey.self] = newValue }
    }
}

/// Shared bounded cache and concurrency gate for inline reply images.
///
/// Thumbnails and path->sha256 mappings live in `TranscriptImageCache` (in-memory bounded LRU),
/// decoded `UIImage` instances live in a bounded `NSCache`, and full-resolution files live
/// on disk under `Caches/chat-reply-images` keyed by verified `sha256`. Invalidated alongside
/// `GramView.Downloads.invalidate()` on sign-out, account removal, and `UITestReset`.
enum ChatReplyImageStore {
    static let cache: TranscriptImageCache = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return TranscriptImageCache(root: base.appendingPathComponent("chat-reply-images", isDirectory: true))
    }()

    private static let decodedThumbnails: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    /// Bounds concurrent thumbnail fetches so a reply with many images does not saturate the
    /// transport or trigger `busy` on `herdr`'s single-permit thumbnail renderer.
    private static let previewSlots = AsyncSlots(limit: 3)

    static func lookupKey(context: ChatReplyImageContext, path: String) -> TranscriptImageLookupKey {
        TranscriptImageLookupKey(
            connection: context.client.connectionID,
            target: context.target,
            topic: context.topic,
            subagent: context.subagent,
            review: context.review,
            replyID: context.replyID,
            path: path
        )
    }

    /// Synchronous frame-1 hit when both thumbnail metadata and decoded `UIImage` are cached.
    static func cachedPreview(
        context: ChatReplyImageContext,
        path: String
    ) -> (image: UIImage, meta: CachedTranscriptImageThumbnail)? {
        let key = lookupKey(context: context, path: path)
        guard let meta = cache.cachedThumbnail(for: key),
              let image = decodedThumbnails.object(forKey: meta.sha256 as NSString)
        else { return nil }
        return (image, meta)
    }

    /// Loads an inline preview for `path` (thumbnail first, automatic full-download fallback
    /// on `thumbnail_unavailable` for GIF/WebP), caching both metadata and decoded `UIImage`.
    /// When `forceRefresh` is true (user-initiated Retry), skips the cache and fetches fresh bytes.
    static func loadPreview(
        context: ChatReplyImageContext,
        path: String,
        forceRefresh: Bool = false
    ) async throws -> (image: UIImage, meta: CachedTranscriptImageThumbnail) {
        let key = lookupKey(context: context, path: path)
        if !forceRefresh, let meta = cache.cachedThumbnail(for: key) {
            if let hit = decodedThumbnails.object(forKey: meta.sha256 as NSString) {
                return (hit, meta)
            }
            let epoch = cache.currentEpoch
            if let decoded = await decodeOffMain(meta.data) {
                if cache.currentEpoch == epoch {
                    storeDecoded(decoded, sha256: meta.sha256)
                }
                return (decoded, meta)
            }
        }

        try await previewSlots.acquire()
        defer { previewSlots.release() }

        let epoch = cache.currentEpoch
        let fetched = try await context.client.transcriptImagePreview(
            target: context.target,
            path: path,
            topic: context.topic,
            subagent: context.subagent,
            review: context.review
        )
        try Task.checkCancellation()

        guard let decoded = await decodeOffMain(fetched.data) else {
            throw TranscriptImageError.invalidImage
        }
        try Task.checkCancellation()

        let meta: CachedTranscriptImageThumbnail
        switch fetched {
        case .thumbnail(let thumb):
            meta = CachedTranscriptImageThumbnail(
                name: thumb.name,
                mime: thumb.mime,
                size: thumb.size,
                sha256: thumb.sha256,
                width: thumb.width,
                height: thumb.height,
                data: thumb.data,
                isFullFallback: false
            )
            cache.storeThumbnail(meta, for: key, epoch: epoch)
        case .full(let full):
            let width = UInt32(max(1, Int(decoded.size.width * decoded.scale)))
            let height = UInt32(max(1, Int(decoded.size.height * decoded.scale)))
            meta = CachedTranscriptImageThumbnail(
                name: full.name,
                mime: full.mime,
                size: full.size,
                sha256: full.sha256,
                width: width,
                height: height,
                data: full.data,
                isFullFallback: true
            )
            cache.storeFullImage(full, for: key, epoch: epoch)
            cache.storeThumbnail(meta, for: key, epoch: epoch)
        }

        if cache.currentEpoch == epoch {
            storeDecoded(decoded, sha256: meta.sha256)
        }
        return (decoded, meta)
    }

    /// Loads the full-resolution image for `GramFileViewer` (QuickLook): instant hit when
    /// already cached on disk under `sha256`, otherwise downloads in 512 KiB chunks and stores.
    static func loadFullPreview(
        context: ChatReplyImageContext,
        path: String,
        knownSHA256: String?,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> GramPreview {
        let key = lookupKey(context: context, path: path)
        if let sha = knownSHA256 {
            if let hit = cache.cachedFullFile(sha256: sha) {
                return try GramPreviewRouter.preview(data: nil, name: hit.name, mime: hit.mime, cachedAt: hit.url)
            }
        } else if let hit = cache.cachedFullFile(for: key) {
            return try GramPreviewRouter.preview(data: nil, name: hit.name, mime: hit.mime, cachedAt: hit.url)
        }

        let epoch = cache.currentEpoch
        let full = try await context.client.transcriptImageDownload(
            target: context.target,
            path: path,
            topic: context.topic,
            subagent: context.subagent,
            review: context.review,
            onProgress: onProgress
        )
        try Task.checkCancellation()

        let stored = cache.storeFullImage(full, for: key, epoch: epoch)
        return try GramPreviewRouter.preview(
            data: stored == nil ? full.data : nil,
            name: stored?.name ?? full.name,
            mime: stored?.mime ?? full.mime,
            cachedAt: stored?.url
        )
    }

    /// True when `url` is a cached full-resolution reply image, so `GramPreviewRouter.discard`
    /// keeps it on disk after QuickLook dismisses.
    static func isCached(_ url: URL) -> Bool {
        cache.containsCachedURL(url)
    }

    /// Wipes all cached thumbnails, decoded images, and full-resolution files.
    static func invalidate() {
        cache.invalidate()
        decodedThumbnails.removeAllObjects()
    }

    private static func storeDecoded(_ image: UIImage, sha256: String) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        decodedThumbnails.setObject(image, forKey: sha256 as NSString, cost: cost)
    }

    private static func decodeOffMain(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            decodeBounded(data)
        }.value
    }

    /// Decodes raster bytes with ImageIO downsampling capped at 1024 px so a large GIF/WebP
    /// fallback never allocates an unbounded bitmap for an inline preview card.
    private static func decodeBounded(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(HerdrClient.transcriptImageMaxMaxPx),
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }
}

/// Renders a local image referenced in an assistant reply (`ChatMarkdownBlock.image`) as a
/// neutral surface card with a 1 px hairline border, aspect-preserving inline thumbnail,
/// optional alt caption, neutral fallback chip when unsupported/missing/failed, and
/// tap-to-open full-resolution QuickLook preview (`.gramFileViewer`).
struct ChatReplyImageView: View {
    let path: String
    let alt: String

    @Environment(\.chatReplyImageContext) private var context
    @Environment(\.chatTextScale) private var textScale

    @State private var loaded: (image: UIImage, meta: CachedTranscriptImageThumbnail)?
    @State private var failure: Failure?
    @State private var retryNonce = 0
    @State private var openingFull = false
    @State private var openProgress: (received: Int, total: Int)?
    @State private var openFailure: String?
    @State private var preview: GramPreview?
    @State private var openTask: Task<Void, Never>?

    private static let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
    private static let maxInlineHeight: CGFloat = 360
    private static let loadingHeight: CGFloat = 140

    private struct LoadKey: Equatable {
        let context: ChatReplyImageContext?
        let path: String
        let retryNonce: Int
    }

    private struct Failure: Equatable {
        let reason: String
        let retryable: Bool
    }

    private var displayName: String {
        let base = URL(fileURLWithPath: path).lastPathComponent
        return base.isEmpty ? path : base
    }

    /// Synchronous frame-1 cache read so scrolling back onto an already-loaded image draws
    /// immediately without flashing the loading placeholder.
    private var shown: (image: UIImage, meta: CachedTranscriptImageThumbnail)? {
        if let loaded { return loaded }
        guard retryNonce == 0, let context, context.supported == true else { return nil }
        return ChatReplyImageStore.cachedPreview(context: context, path: path)
    }

    var body: some View {
        Group {
            if let shown {
                imageCard(image: shown.image, meta: shown.meta)
            } else if let context {
                switch context.supported {
                case .some(false):
                    fallbackChip(reason: "Update herdr to view inline images", retryable: false)
                case .none:
                    loadingCard
                case .some(true):
                    if let failure {
                        fallbackChip(reason: failure.reason, retryable: failure.retryable)
                    } else {
                        loadingCard
                    }
                }
            } else {
                fallbackChip(reason: "Image preview unavailable", retryable: false)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .task(id: LoadKey(context: context, path: path, retryNonce: retryNonce)) {
            await loadInlinePreview()
        }
        .gramFileViewer($preview)
        .onDisappear { openTask?.cancel() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-reply-image")
    }

    // MARK: - Subviews

    private var loadingCard: some View {
        VStack(spacing: DesignTokens.Space.stackSmall) {
            Spinner(label: "Loading \(displayName)")
            Text(displayName)
                .font(Typography.machine(12 * textScale))
                .foregroundStyle(Palette.textFaint)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, DesignTokens.Space.stackLarge)
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.loadingHeight)
        .background(Palette.surface, in: Self.shape)
        .overlay(Self.shape.strokeBorder(Palette.hairlineQuiet, lineWidth: DesignTokens.Size.hairline))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-reply-image-loading")
    }

    private func imageCard(image: UIImage, meta: CachedTranscriptImageThumbnail) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            VStack(alignment: .leading, spacing: 0) {
                Button { openFullScreen(meta: meta) } label: {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: Self.maxInlineHeight)
                        .frame(maxWidth: .infinity)
                        .background(Palette.ground)
                        .overlay {
                            if openingFull {
                                ZStack {
                                    Palette.scrim
                                    VStack(spacing: DesignTokens.Space.stackSmall) {
                                        Spinner(label: "Opening full image")
                                        if let openProgress, openProgress.total > 0 {
                                            ProgressBar(
                                                label: "Downloading image",
                                                fraction: Double(openProgress.received) / Double(openProgress.total)
                                            )
                                            .frame(width: 140)
                                        }
                                    }
                                    .padding(DesignTokens.Space.stackLarge)
                                    .background(Palette.surface, in: Self.shape)
                                    .overlay(Self.shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
                                }
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(openingFull)
                .accessibilityLabel(alt.isEmpty ? "Open \(displayName)" : "\(alt), open \(displayName)")
                .accessibilityHint("Opens full resolution image")
                .accessibilityIdentifier("chat-reply-image-open")

                if !alt.isEmpty {
                    Rectangle()
                        .fill(Palette.hairlineQuiet)
                        .frame(height: DesignTokens.Size.hairline)
                    Text(alt)
                        .font(Typography.app(13 * textScale))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, DesignTokens.Space.stackLarge)
                        .padding(.vertical, DesignTokens.Space.stackMedium)
                        .accessibilityIdentifier("chat-reply-image-caption")
                }
            }
            .background(Palette.surface, in: Self.shape)
            .clipShape(Self.shape)
            .overlay(Self.shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))

            if let openFailure {
                Text(openFailure)
                    .font(Typography.app(12 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-reply-image-open-error")
            }
        }
    }

    private func fallbackChip(reason: String, retryable: Bool) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.stackMedium) {
            Image(systemName: "photo")
                .font(.system(size: DesignTokens.Size.icon * textScale, weight: .regular))
                .foregroundStyle(Palette.textFaint)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(displayName)
                    .font(Typography.machine(13 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(alt.isEmpty ? reason : "\(alt) · \(reason)")
                    .font(Typography.app(12 * textScale))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if retryable {
                Button("Retry") {
                    failure = nil
                    retryNonce += 1
                }
                .buttonStyle(.capsule(.plain, .compact))
                .accessibilityIdentifier("chat-reply-image-retry")
            }
        }
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .padding(.vertical, DesignTokens.Space.stackMedium)
        .background(Palette.surface, in: Self.shape)
        .overlay(Self.shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-reply-image-fallback")
    }

    // MARK: - Loading & Full-Screen Open

    private func loadInlinePreview() async {
        guard let context, context.supported == true else { return }
        let forceRefresh = retryNonce > 0
        if !forceRefresh, let hit = ChatReplyImageStore.cachedPreview(context: context, path: path) {
            loaded = hit
            failure = nil
            return
        }
        failure = nil
        do {
            let result = try await ChatReplyImageStore.loadPreview(
                context: context,
                path: path,
                forceRefresh: forceRefresh
            )
            guard !Task.isCancelled else { return }
            loaded = result
            failure = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            failure = Self.describe(error)
        }
    }

    private func openFullScreen(meta: CachedTranscriptImageThumbnail) {
        guard let context, !openingFull else { return }
        openingFull = true
        openProgress = nil
        openFailure = nil
        openTask = Task { @MainActor in
            defer {
                openingFull = false
                openProgress = nil
            }
            do {
                let nextPreview = try await ChatReplyImageStore.loadFullPreview(
                    context: context,
                    path: path,
                    knownSHA256: meta.sha256,
                    onProgress: { received, total in
                        Task { @MainActor in
                            openProgress = (received, total)
                        }
                    }
                )
                try Task.checkCancellation()
                preview = nextPreview
            } catch is CancellationError {
            } catch {
                openFailure = Self.describe(error).reason
            }
        }
    }

    private static func describe(_ error: Error) -> Failure {
        if let imageError = error as? TranscriptImageError {
            let reason: String
            switch imageError {
            case .unsupported:
                reason = "Update herdr to view inline images"
            case .notFound:
                reason = "Image file not found"
            case .imageTooLarge:
                reason = "Image exceeds 25 MB limit"
            case .invalidImage:
                reason = "Unsupported or unreadable image"
            case .notReferenced:
                reason = "Image not referenced in transcript"
            case .busy:
                reason = "Server busy rendering images"
            case .thumbnailUnavailable, .invalidData:
                reason = "Couldn't decode image"
            case .refused(let api):
                reason = api.message.isEmpty ? "Couldn't load image" : api.message
            }
            return Failure(reason: reason, retryable: imageError.isRetryable)
        }
        return Failure(reason: "Couldn't load image", retryable: true)
    }
}
