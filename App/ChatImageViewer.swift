import HerdrKit
import ImageIO
import SwiftUI
import UIKit

/// One image entry extracted from an assistant reply's markdown blocks, used to populate
/// the 1C full-screen image viewer's swipe gallery and bottom filmstrip.
struct ChatImageGalleryEntry: Equatable, Identifiable, Sendable {
    let id: String
    let path: String
    let alt: String

    init(index: Int, path: String, alt: String) {
        self.id = "\(index):\(path)"
        self.path = path
        self.alt = alt
    }
}

private struct ChatReplyImageGalleryKey: EnvironmentKey {
    static let defaultValue: [ChatImageGalleryEntry] = []
}

extension EnvironmentValues {
    var chatReplyImageGallery: [ChatImageGalleryEntry] {
        get { self[ChatReplyImageGalleryKey.self] }
        set { self[ChatReplyImageGalleryKey.self] = newValue }
    }
}

extension ChatMarkdownBlock {
    /// Collects all `.image(path:alt:)` blocks in document order, recursing into nested
    /// lists, callouts, details, and sections.
    static func collectImages(in blocks: [ChatMarkdownBlock]) -> [ChatImageGalleryEntry] {
        var entries: [ChatImageGalleryEntry] = []
        func walk(_ list: [ChatMarkdownBlock]) {
            for block in list {
                switch block {
                case .image(let path, let alt):
                    entries.append(ChatImageGalleryEntry(index: entries.count, path: path, alt: alt))
                case .list(_, _, let items):
                    for item in items {
                        for image in item.images {
                            entries.append(ChatImageGalleryEntry(index: entries.count, path: image.path, alt: image.alt))
                        }
                    }
                case .callout(_, _, let body), .details(_, let body), .section(_, let body):
                    walk(body)
                case .paragraph, .heading, .code, .diagram, .math, .table, .quote, .rule:
                    break
                }
            }
        }
        walk(blocks)
        return entries
    }
}

/// An image shown inside `ChatImageViewer`: either an inline reply image loaded through
/// `ChatReplyImageStore`, an already-local image file, or a sent Gram image attachment
/// loaded lazily through `GramFileCache` + `HerdrClient.gramGetFileChunked`.
enum ChatImageViewerItem: Identifiable, Equatable {
    case reply(id: String, context: ChatReplyImageContext, path: String, alt: String)
    case local(id: String, url: URL, name: String)
    case gramAttachment(id: String, messageID: String, name: String, client: HerdrClient)

    static func == (lhs: ChatImageViewerItem, rhs: ChatImageViewerItem) -> Bool {
        switch (lhs, rhs) {
        case (.reply(let lID, let lCtx, let lPath, let lAlt),
              .reply(let rID, let rCtx, let rPath, let rAlt)):
            return lID == rID && lCtx == rCtx && lPath == rPath && lAlt == rAlt
        case (.local(let lID, let lURL, let lName),
              .local(let rID, let rURL, let rName)):
            return lID == rID && lURL == rURL && lName == rName
        case (.gramAttachment(let lID, let lMsg, let lName, _),
              .gramAttachment(let rID, let rMsg, let rName, _)):
            return lID == rID && lMsg == rMsg && lName == rName
        default:
            return false
        }
    }

    var id: String {
        switch self {
        case .reply(let id, _, _, _): return id
        case .local(let id, _, _): return id
        case .gramAttachment(let id, _, _, _): return id
        }
    }

    var displayName: String {
        switch self {
        case .reply(_, _, let path, let alt):
            if !alt.isEmpty { return alt }
            let base = URL(fileURLWithPath: path).lastPathComponent
            return base.isEmpty ? path : base
        case .local(_, _, let name):
            return name
        case .gramAttachment(_, _, let name, _):
            return name
        }
    }
}

/// Presentation payload for `.fullScreenCover(item:)` opening the 1C image viewer.
struct ChatImageViewerSession: Identifiable {
    let id = UUID()
    let items: [ChatImageViewerItem]
    let initialIndex: Int
}

/// 1C full-screen image viewer (owner pick Dec 19): full-bleed dark scrim, zero header bar,
/// floating top-right Share / Zoom / Close controls, swipeable pinch/double-tap zoomable
/// stage, and a compact 42×42 bottom thumbnail filmstrip when multiple images are present.
struct ChatImageViewer: View {
    let items: [ChatImageViewerItem]
    @State private var currentIndex: Int
    @State private var isZoomed = false
    @State private var desiredZoomed = false
    @State private var zoomCommandNonce = 0
    @State private var loadedFiles: [String: URL] = [:]
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var tempURLs: [URL] = []

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(items: [ChatImageViewerItem], initialIndex: Int) {
        self.items = items
        let clamped = items.isEmpty ? 0 : min(max(0, initialIndex), items.count - 1)
        self._currentIndex = State(initialValue: clamped)
    }

    private var activeItem: ChatImageViewerItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    var body: some View {
        ZStack {
            Palette.groundMachine
                .ignoresSafeArea()

            if !items.isEmpty {
                TabView(selection: $currentIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        ChatImageViewerPage(
                            item: item,
                            isActive: index == currentIndex,
                            desiredZoomed: index == currentIndex ? desiredZoomed : false,
                            zoomCommandNonce: index == currentIndex ? zoomCommandNonce : 0,
                            onZoomChange: { zoomed in
                                if index == currentIndex {
                                    isZoomed = zoomed
                                }
                            },
                            onFileReady: { url, isTemp in
                                loadedFiles[item.id] = url
                                if isTemp { tempURLs.append(url) }
                            },
                            onThumbnailReady: { image in
                                thumbnails[item.id] = image
                            }
                        )
                        .padding(.bottom, items.count > 1 ? 76 : 0)
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                topActions
                Spacer(minLength: 0)
                if items.count > 1 {
                    filmstrip
                }
            }
        }
        .statusBarHidden(false)
        .onChange(of: currentIndex) { _, _ in
            isZoomed = false
            desiredZoomed = false
        }
        .onDisappear {
            for url in tempURLs {
                GramPreviewRouter.discard(url)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-image-viewer")
    }

    // MARK: - Top-Right Edge Chrome (Share / Zoom / Close)

    private var topActions: some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            Spacer(minLength: 0)
            if let activeItem, let fileURL = loadedFiles[activeItem.id] {
                ShareLink(item: fileURL) {
                    chromeCircle(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share")
                .accessibilityIdentifier("chat-image-viewer-share")
            } else {
                chromeCircle(systemName: "square.and.arrow.up")
                    .opacity(0.45)
                    .accessibilityLabel("Share")
                    .accessibilityIdentifier("chat-image-viewer-share")
            }

            Button {
                desiredZoomed = !isZoomed
                zoomCommandNonce += 1
            } label: {
                chromeCircle(systemName: isZoomed ? "minus.magnifyingglass" : "plus.magnifyingglass")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isZoomed ? "Zoom out" : "Zoom in")
            .accessibilityIdentifier("chat-image-viewer-zoom")

            Button {
                dismiss()
            } label: {
                chromeCircle(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .accessibilityLabel("Close")
            .accessibilityIdentifier("chat-image-viewer-close")
        }
        .padding(.top, DesignTokens.Space.stackLarge)
        .padding(.trailing, DesignTokens.Space.screenInset)
    }

    private func chromeCircle(systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Palette.text)
            .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
            .background(.ultraThinMaterial, in: Circle())
            .background(Palette.surface.opacity(0.68), in: Circle())
            .overlay(Circle().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
            .contentShape(.interaction, TouchTarget(dx: 4, dy: 4))
    }

    // MARK: - Bottom 42×42 Filmstrip

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        let active = index == currentIndex
                        Button {
                            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                                currentIndex = index
                            }
                        } label: {
                            Group {
                                if let thumb = thumbnails[item.id] {
                                    Image(uiImage: thumb)
                                        .resizable()
                                        .interpolation(.high)
                                        .scaledToFill()
                                } else {
                                    ZStack {
                                        Palette.groundMachine
                                        Image(systemName: "photo")
                                            .font(.system(size: 13))
                                            .foregroundStyle(Palette.textFaint)
                                    }
                                }
                            }
                            .frame(width: 42, height: 42)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(active ? Palette.text : .clear, lineWidth: 1.5)
                            )
                            .opacity(active ? 1 : 0.62)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                        .accessibilityLabel(item.displayName)
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .accessibilityIdentifier("chat-image-viewer-thumb-\(index)")
                    }
                }
            }
            .fixedSize(horizontal: items.count <= 6, vertical: true)
            .padding(5)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .background(Palette.surface.opacity(0.72), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
            )
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.bottom, DesignTokens.Space.stackLarge)
            .onChange(of: currentIndex) { _, newIndex in
                withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-image-viewer-filmstrip")
    }
}

// MARK: - Single Page

private struct ChatImageViewerPage: View {
    let item: ChatImageViewerItem
    let isActive: Bool
    let desiredZoomed: Bool
    let zoomCommandNonce: Int
    let onZoomChange: (Bool) -> Void
    let onFileReady: (URL, Bool) -> Void
    let onThumbnailReady: (UIImage) -> Void

    @State private var fullImage: UIImage?
    @State private var previewImage: UIImage?
    @State private var loading = false
    @State private var progress: (received: Int, total: Int)?
    @State private var failure: String?
    @State private var retryNonce = 0

    var body: some View {
        ZStack {
            if let image = fullImage ?? previewImage {
                ZoomableImageCanvas(
                    image: image,
                    desiredZoomed: desiredZoomed,
                    zoomCommandNonce: zoomCommandNonce,
                    onZoomChange: onZoomChange
                )
            } else if let failure {
                VStack(spacing: DesignTokens.Space.stackMedium) {
                    Image(systemName: "photo")
                        .font(.system(size: 28))
                        .foregroundStyle(Palette.textFaint)
                    Text(failure)
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        self.failure = nil
                        retryNonce += 1
                    }
                    .buttonStyle(.capsule(.secondary, .compact))
                }
                .padding(DesignTokens.Space.rowLead)
            }

            if loading {
                VStack(spacing: DesignTokens.Space.stackSmall) {
                    Spinner(label: "Loading full image")
                    if let progress, progress.total > 0 {
                        ProgressBar(
                            label: "Downloading image",
                            fraction: Double(progress.received) / Double(progress.total)
                        )
                        .frame(width: 140)
                    }
                }
                .padding(DesignTokens.Space.stackLarge)
                .background(Palette.surface.opacity(0.9), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                        .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: "\(item.id):\(retryNonce)") {
            await loadThumbnailIfNeeded()
            if isActive {
                await loadFullIfNeeded()
            }
        }
        .onChange(of: isActive) { _, active in
            if active, fullImage == nil, !loading {
                Task { await loadFullIfNeeded() }
            }
        }
    }

    private func loadThumbnailIfNeeded() async {
        switch item {
        case .local(_, let url, _):
            if let decoded = await Self.decodeLocal(url: url, maxPixelSize: 256) {
                previewImage = decoded
                onThumbnailReady(decoded)
            }
        case .reply(_, let context, let path, _):
            if let hit = ChatReplyImageStore.cachedPreview(context: context, path: path) {
                previewImage = hit.image
                onThumbnailReady(hit.image)
                return
            }
            if let loaded = try? await ChatReplyImageStore.loadPreview(context: context, path: path) {
                guard !Task.isCancelled else { return }
                previewImage = loaded.image
                onThumbnailReady(loaded.image)
            }
        case .gramAttachment(_, let messageID, _, let client):
            if let hit = GramFileCache.cached(id: messageID, in: GramView.Downloads.root),
               let decoded = await Self.decodeLocal(url: hit.url, maxPixelSize: 256) {
                previewImage = decoded
                onThumbnailReady(decoded)
                return
            }
            let epoch = GramView.Downloads.currentEpoch
            if let opened = try? await GramFileCache.open(
                id: messageID,
                in: GramView.Downloads.root,
                download: { try await client.gramGetFileChunked(id: messageID) },
                store: { data, name, mime in
                    GramView.Downloads.store(data, id: messageID, name: name, mime: mime, epoch: epoch)
                }
            ) {
                guard !Task.isCancelled else { return }
                switch opened {
                case .cached(let hit):
                    if let decoded = await Self.decodeLocal(url: hit.url, maxPixelSize: 256) {
                        previewImage = decoded
                        onThumbnailReady(decoded)
                    }
                case .downloaded(_, _, let data, let cached):
                    if let cached, let decoded = await Self.decodeLocal(url: cached.url, maxPixelSize: 256) {
                        previewImage = decoded
                        onThumbnailReady(decoded)
                    } else if let img = UIImage(data: data) {
                        previewImage = img
                        onThumbnailReady(img)
                    }
                }
            }
        }
    }

    private func loadFullIfNeeded() async {
        guard fullImage == nil, !loading else { return }
        loading = true
        progress = nil
        failure = nil
        defer {
            loading = false
            progress = nil
        }

        switch item {
        case .local(_, let url, _):
            onFileReady(url, false)
            if let decoded = await Self.decodeLocal(url: url, maxPixelSize: 4096) {
                fullImage = decoded
                if previewImage == nil { onThumbnailReady(decoded) }
            } else {
                failure = "Couldn't decode image"
            }

        case .reply(_, let context, let path, _):
            do {
                let meta: CachedTranscriptImageThumbnail
                if let hit = ChatReplyImageStore.cachedPreview(context: context, path: path) {
                    previewImage = hit.image
                    onThumbnailReady(hit.image)
                    meta = hit.meta
                } else {
                    let loaded = try await ChatReplyImageStore.loadPreview(context: context, path: path)
                    try Task.checkCancellation()
                    previewImage = loaded.image
                    onThumbnailReady(loaded.image)
                    meta = loaded.meta
                }

                let file = try await ChatReplyImageStore.loadFullFile(
                    context: context,
                    path: path,
                    expectedSHA256: meta.sha256,
                    onProgress: { received, total in
                        Task { @MainActor in
                            progress = (received, total)
                        }
                    }
                )
                try Task.checkCancellation()
                onFileReady(file.url, file.isTemp)
                if let decoded = await Self.decodeLocal(url: file.url, maxPixelSize: 4096) {
                    fullImage = decoded
                } else if previewImage == nil {
                    failure = "Couldn't decode image"
                }
            } catch is CancellationError {
            } catch {
                if previewImage == nil {
                    failure = ChatReplyImageView.describeError(error)
                }
            }

        case .gramAttachment(_, let messageID, _, let client):
            do {
                let epoch = GramView.Downloads.currentEpoch
                let opened = try await GramFileCache.open(
                    id: messageID,
                    in: GramView.Downloads.root,
                    download: {
                        try await client.gramGetFileChunked(id: messageID) { received, total in
                            Task { @MainActor in
                                progress = (received, total)
                            }
                        }
                    },
                    store: { data, name, mime in
                        GramView.Downloads.store(data, id: messageID, name: name, mime: mime, epoch: epoch)
                    }
                )
                try Task.checkCancellation()
                switch opened {
                case .cached(let hit):
                    onFileReady(hit.url, false)
                    if let decoded = await Self.decodeLocal(url: hit.url, maxPixelSize: 4096) {
                        fullImage = decoded
                        if previewImage == nil { onThumbnailReady(decoded) }
                    } else {
                        failure = "Couldn't decode image"
                    }
                case .downloaded(let name, let mime, let data, let cached):
                    if let cached {
                        onFileReady(cached.url, false)
                        if let decoded = await Self.decodeLocal(url: cached.url, maxPixelSize: 4096) {
                            fullImage = decoded
                            if previewImage == nil { onThumbnailReady(decoded) }
                        } else if let img = UIImage(data: data) {
                            fullImage = img
                            if previewImage == nil { onThumbnailReady(img) }
                        } else {
                            failure = "Couldn't decode image"
                        }
                    } else {
                        let routed = try? GramPreviewRouter.preview(data: data, name: name, mime: mime, cachedAt: nil)
                        if case .quickLook(let url) = routed {
                            onFileReady(url, true)
                        }
                        if let img = UIImage(data: data) {
                            fullImage = img
                            if previewImage == nil { onThumbnailReady(img) }
                        } else {
                            failure = "Couldn't decode image"
                        }
                    }
                }
            } catch is CancellationError {
            } catch {
                if previewImage == nil {
                    if GuestError.classify(error) == .forbidden {
                        failure = "This file is not shared with you."
                    } else {
                        failure = "Couldn't open the file: \((error as? APIError)?.message ?? error.localizedDescription)"
                    }
                }
            }
        }
    }

    private static func decodeLocal(url: URL, maxPixelSize: Int) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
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
}

// MARK: - Pinch + Double-Tap Zoomable UIScrollView

private struct ZoomableImageCanvas: UIViewRepresentable {
    let image: UIImage
    let desiredZoomed: Bool
    let zoomCommandNonce: Int
    let onZoomChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onZoomChange: onZoomChange)
    }

    func makeUIView(context: Context) -> ZoomableImageScrollView {
        let scrollView = ZoomableImageScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        context.coordinator.scrollView = scrollView
        scrollView.setImage(image)
        return scrollView
    }

    func updateUIView(_ scrollView: ZoomableImageScrollView, context: Context) {
        context.coordinator.onZoomChange = onZoomChange
        if scrollView.imageView.image !== image {
            scrollView.setImage(image)
        }
        if context.coordinator.lastZoomCommandNonce != zoomCommandNonce {
            context.coordinator.lastZoomCommandNonce = zoomCommandNonce
            let target: CGFloat = desiredZoomed ? 2.0 : 1.0
            scrollView.setZoomScale(target, animated: true)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var scrollView: ZoomableImageScrollView?
        var onZoomChange: (Bool) -> Void
        var lastZoomCommandNonce = 0

        init(onZoomChange: @escaping (Bool) -> Void) {
            self.onZoomChange = onZoomChange
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ZoomableImageScrollView)?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ZoomableImageScrollView)?.centerImage()
            onZoomChange(scrollView.zoomScale > 1.05)
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: scrollView.imageView)
                let zoomScale: CGFloat = 2.0
                let size = CGSize(
                    width: scrollView.bounds.width / zoomScale,
                    height: scrollView.bounds.height / zoomScale
                )
                let origin = CGPoint(
                    x: point.x - size.width / 2,
                    y: point.y - size.height / 2
                )
                scrollView.zoom(to: CGRect(origin: origin, size: size), animated: true)
            }
        }
    }
}

private final class ZoomableImageScrollView: UIScrollView {
    let imageView = UIImageView()
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setImage(_ image: UIImage) {
        imageView.image = image
        setZoomScale(1.0, animated: false)
        layoutImageToFit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            if zoomScale <= 1.01 {
                layoutImageToFit()
            } else {
                centerImage()
            }
        }
    }

    private func layoutImageToFit() {
        guard let image = imageView.image, bounds.width > 0, bounds.height > 0 else { return }
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let fitted = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        centerImage()
    }

    func centerImage() {
        let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
        let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
        imageView.center = CGPoint(x: contentSize.width * 0.5 + offsetX, y: contentSize.height * 0.5 + offsetY)
    }
}
