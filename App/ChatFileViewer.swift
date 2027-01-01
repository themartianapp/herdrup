import HerdrKit
import ImageIO
import os
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private let chatFileViewerLog = Logger(subsystem: "herdrup", category: "chat-file-viewer")

@MainActor @Observable
private final class ChatFileViewerState {
    enum LoadState {
        case loading(progress: Double?)
        case pdf(Data)
        case pdfFile(URL)
        case sheet(ChatTableDocument, rawText: String)
        case quickLook(URL)
        case media(ChatFileMediaController)
        case svg(sanitizedHTML: String)
        case rasterImage(Data)
        case interactivePage
        case markdown(String)
        case sourceCode(String)
        case unsupported(message: String)
        case failed(ChatFileLoadError)
    }

    var loadState: LoadState = .loading(progress: nil)
    var stagedURL: URL?
    var rawBytes: Data?
    var showExporter = false
    var showShareSheet = false
    var exportError: String? = nil
    var showSource = false
    var wrapLines = false
    var imageZoom: CGFloat = 1
    var reloadNonce = 0
}

/// Unified file viewer owned by the viewers layer (`SPEC-step2.md` §3 & §5).
///
/// Seam signature: `ChatFileViewer(file: file, controls: $controls)`.
/// Reports contextual floating controls (PDF page navigation/zoom/search, media playback,
/// table row count/copy, image zoom, markdown/HTML raw toggle) through `controls`.
struct ChatFileViewer: View {
    let file: ChatFile
    @Binding var controls: [ViewerControl]
    var source: (any ChatFileRangeSource)? = nil
    var preloadedData: Data? = nil
    var pageAssetLoader: InteractivePageAssetLoader? = nil
    var agentWorkingDirectory: String? = nil
    /// The agent whose panel shows the file; an interactive page is kept running for it.
    var keptFor: ChatToolsAgentKey? = nil
    var limits: ChatFileLimits = .default
    var reloadTrigger: Int = 0
    var saveTrigger: Int = 0
    var shareTrigger: Int = 0

    @Environment(\.chatFileSourceProvider) private var envSourceProvider
    @State private var state = ChatFileViewerState()

    private var effectiveSource: (any ChatFileRangeSource)? {
        source ?? envSourceProvider?(file)
    }

    private var effectivePageAssetLoader: InteractivePageAssetLoader? {
        if let pageAssetLoader { return pageAssetLoader }
        if let preloadedData {
            return .inMemory(entryPath: file.path, data: preloadedData)
        }
        if let src = effectiveSource {
            return .rangeSource(src)
        }
        return nil
    }

    var body: some View {
        ZStack {
            Palette.ground.ignoresSafeArea()
            contentView
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-file-viewer-\(file.kind.rawValue)")
        .task(id: "\(file.id)-\(reloadTrigger)-\(state.reloadNonce)") {
            await loadFile()
        }
        .onChange(of: state.showSource) { _, _ in
            refreshTextModeControls()
        }
        .onChange(of: state.wrapLines) { _, _ in
            refreshTextModeControls()
        }
        .onChange(of: state.imageZoom) { _, _ in
            if case .rasterImage = state.loadState {
                publishImageControls()
            }
        }
        .onChange(of: saveTrigger) { _, newValue in
            if newValue > 0 {
                triggerSave()
            }
        }
        .onChange(of: shareTrigger) { _, newValue in
            if newValue > 0 {
                triggerShare()
            }
        }
        .onDisappear {
            cleanupTempFile()
        }
        .fileExporter(
            isPresented: $state.showExporter,
            document: ChatFileExportDocument(data: state.rawBytes ?? Data()),
            contentType: exportContentType,
            defaultFilename: file.filename
        ) { result in
            if case .failure(let error) = result {
                chatFileViewerLog.warning("fileExporter failed: \(String(describing: error), privacy: .public)")
                state.exportError = ChatFileLoadError.plainMessage(for: error, fallback: "This file could not be saved.")
            }
        }
        .alert(
            "Could not save file",
            isPresented: Binding(
                get: { state.exportError != nil },
                set: { if !$0 { state.exportError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { state.exportError = nil }
        } message: {
            Text(state.exportError ?? "This file could not be saved.")
        }
        .sheet(isPresented: $state.showShareSheet) {
            if let url = shareURL() {
                ChatFileShareSheet(url: url)
            }
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch state.loadState {
        case .loading(let progress):
            loadingView(progress: progress)

        case .pdf(let data):
            ChatFilePDFView(
                data: data,
                limits: limits,
                onControlsChange: { controls = $0 },
                onError: { err in
                    controls = []
                    state.loadState = .failed(err)
                }
            )

        case .pdfFile(let url):
            ChatFilePDFView(
                fileURL: url,
                limits: limits,
                onControlsChange: { controls = $0 },
                onError: { err in
                    controls = []
                    state.loadState = .failed(err)
                }
            )

        case .sheet(let doc, let rawText):
            ChatFileSheetView(
                document: doc,
                rawText: rawText,
                onControlsChange: { controls = $0 }
            )

        case .quickLook(let url):
            ChatFileQuickLookView(
                url: url,
                file: file,
                onControlsChange: { controls = $0 },
                onUnsupported: { message in
                    controls = []
                    state.loadState = .unsupported(message: message)
                }
            )

        case .media(let controller):
            ChatFileMediaView(
                file: file,
                controller: controller,
                onControlsChange: { controls = $0 },
                onError: { err in
                    controls = []
                    state.loadState = .failed(err)
                }
            )

        case .svg(let html):
            HtmlWebView(html: html, allowsJavaScript: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("chat-file-svg-view")

        case .rasterImage(let data):
            ChatFileRasterImageView(
                data: data,
                zoom: $state.imageZoom,
                onDecodeFailure: {
                    controls = []
                    state.loadState = .failed(.corrupted("This image is damaged and could not be opened."))
                }
            )

        case .interactivePage:
            InteractivePageView(
                file: file,
                controls: $controls,
                assetLoader: effectivePageAssetLoader,
                agentWorkingDirectory: agentWorkingDirectory,
                reloadTrigger: reloadTrigger,
                keepKey: keptFor.map { InteractivePageKeeper.Key(agent: $0, path: file.path) },
                onSave: (state.rawBytes != nil || effectiveSource != nil) ? { triggerSave() } : nil
            )

        case .markdown(let text):
            if state.showSource {
                ChatFileCodeView(text: text, language: CodeLanguage(fence: "md"), wrap: state.wrapLines)
            } else {
                ScrollView {
                    ChatMarkdownView(markdown: text, parseImages: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DesignTokens.Space.screenInset)
                        .textSelection(.enabled)
                }
                .accessibilityIdentifier("chat-file-markdown-view")
            }

        case .sourceCode(let text):
            ChatFileCodeView(
                text: text,
                language: CodeLanguage(fence: file.fileExtension),
                wrap: state.wrapLines
            )

        case .unsupported(let message):
            fallbackStateView(
                symbol: file.kind.symbolName,
                message: message,
                canSave: state.rawBytes != nil || effectiveSource != nil,
                canReload: false
            )

        case .failed(let error):
            fallbackStateView(
                symbol: "exclamationmark.triangle",
                message: error.errorDescription ?? "This file could not be opened.",
                canSave: error.allowsExport
                    && !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory)
                    && (state.rawBytes != nil || effectiveSource != nil),
                canReload: error.canReload
            )
        }
    }

    // MARK: - Loading & Fallback States

    private func loadingView(progress: Double?) -> some View {
        VStack(spacing: DesignTokens.Space.stackLarge) {
            if let progress, progress > 0, progress < 1 {
                ProgressView(value: progress)
                    .tint(Palette.brand)
                    .frame(maxWidth: 180)
            } else {
                ProgressView()
                    .tint(Palette.brand)
            }
            Text("Opening \(file.title)…")
                .font(Typography.app(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
        }
        .padding(DesignTokens.Space.screenInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fallbackStateView(
        symbol: String,
        message: String,
        canSave: Bool,
        canReload: Bool
    ) -> some View {
        VStack(spacing: DesignTokens.Space.stackLarge) {
            Image(systemName: symbol)
                .font(.system(size: 32, weight: .medium))
                .foregroundStyle(Palette.textDim)

            Text(message)
                .font(Typography.app(DesignTokens.Text.Empty.size))
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
                .accessibilityIdentifier("chat-file-viewer-error-message")

            HStack(spacing: DesignTokens.Space.stackMedium) {
                if canSave {
                    Button {
                        triggerSave()
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                            .foregroundStyle(Palette.onAccent)
                            .padding(.horizontal, DesignTokens.Space.screenInset)
                            .frame(height: DesignTokens.Size.control)
                            .background(Palette.brand, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat-file-save-button")

                    Button {
                        triggerShare()
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                            .foregroundStyle(Palette.text)
                            .padding(.horizontal, DesignTokens.Space.screenInset)
                            .frame(height: DesignTokens.Size.control)
                            .background(Palette.surface, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat-file-share-button")
                }

                if canReload {
                    Button {
                        state.reloadNonce += 1
                    } label: {
                        Label("Reload", systemImage: "arrow.clockwise")
                            .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                            .foregroundStyle(Palette.text)
                            .padding(.horizontal, DesignTokens.Space.screenInset)
                            .frame(height: DesignTokens.Size.control)
                            .background(Palette.surface, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("chat-file-reload-button")
                }
            }
        }
        .padding(DesignTokens.Space.screenInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Loading Pipeline

    @MainActor
    private func loadFile() async {
        cleanupTempFile()
        controls = []
        state.rawBytes = nil
        state.showSource = false
        state.wrapLines = false
        state.imageZoom = 1
        state.loadState = .loading(progress: nil)

        if ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory) {
            state.loadState = .failed(.secretFileNotAllowed)
            return
        }

        if !file.exists && preloadedData == nil {
            state.loadState = .failed(.notFound)
            return
        }

        // Interactive HTML pages (Step 3): served in an isolated WKWebView with scripts enabled
        // and network/bridge/storage/traversal blocked by InteractivePageView.
        if file.kind == .page {
            if let preloadedData {
                state.rawBytes = preloadedData
            }
            state.loadState = .interactivePage
            return
        }

        // Archive / other: never parse as a document; offer Save & Share directly.
        if file.kind == .archive || file.kind == .other {
            if let preloadedData {
                state.rawBytes = preloadedData
            }
            let label = file.kind == .archive ? "Archive files cannot be previewed here." : "This file cannot be previewed here."
            state.loadState = .unsupported(message: label)
            return
        }

        // Audio / Video: stream byte ranges over `fs.read_range` when supported.
        if file.kind.isStreamableMedia {
            if let preloadedData {
                state.rawBytes = preloadedData
                do {
                    let url = try ChatFileTempStore.writeTemp(data: preloadedData, filename: file.filename)
                    state.stagedURL = url
                    let controller = ChatFileMediaController(localURL: url, isVideo: file.kind == .video)
                    state.loadState = .media(controller)
                } catch {
                    chatFileViewerLog.warning("media staging failed: \(String(describing: error), privacy: .public)")
                    state.loadState = .failed(ChatFileLoadError.from(error))
                }
                return
            }
            guard let src = effectiveSource else {
                state.loadState = .failed(.connectionLost)
                return
            }
            if await src.supportsRangeRead {
                let controller = ChatFileMediaController(file: file, source: src, cwd: agentWorkingDirectory)
                state.loadState = .media(controller)
                return
            }
            // Host lacks `fs_read_range`: fall back cleanly to legacy limits or explain why not.
            do {
                let loaded = try await ChatFileReader.readAll(file: file, source: src, limits: limits, cwd: agentWorkingDirectory)
                state.rawBytes = loaded.data
                let url = try ChatFileTempStore.writeTemp(data: loaded.data, filename: file.filename)
                state.stagedURL = url
                let controller = ChatFileMediaController(localURL: url, isVideo: file.kind == .video)
                state.loadState = .media(controller)
            } catch let error as ChatFileLoadError {
                state.loadState = .failed(error)
            } catch {
                chatFileViewerLog.warning("media legacy load failed: \(String(describing: error), privacy: .public)")
                state.loadState = .failed(ChatFileLoadError.from(error))
            }
            return
        }

        // Delimited tables (CSV/TSV): read only a bounded prefix via `fs.read_range` and parse
        // off the main thread so large tables (e.g. 23 MB CSV) show rows immediately.
        if file.kind == .sheet && ChatFileKind.isDelimitedTable(path: file.path, mime: file.mime) {
            await loadDelimitedTable()
            return
        }

        // Large PDFs: stream directly to disk via `fs.read_range` when supported so PDFKit can
        // memory-map the file instead of duplicating a 36 MB heap buffer.
        if file.kind == .pdf, preloadedData == nil, let src = effectiveSource, await src.supportsRangeRead {
            await loadStreamedPDF(source: src)
            return
        }

        // Non-streaming kinds: obtain bytes from preloaded fixture or `ChatFileReader`.
        let data: Data
        let effectiveMime: String
        if let preloadedData {
            let kind = file.kind
            let path = file.path
            let mime = file.mime
            let activeLimits = limits
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ChatFileReader.validateBytes(
                        preloadedData,
                        kind: kind,
                        path: path,
                        mime: mime,
                        limits: activeLimits
                    )
                }.value
            } catch let error as ChatFileLoadError {
                state.rawBytes = preloadedData
                state.loadState = .failed(error)
                return
            } catch {
                chatFileViewerLog.warning("preloaded validation failed: \(String(describing: error), privacy: .public)")
                state.rawBytes = preloadedData
                state.loadState = .failed(.corrupted(""))
                return
            }
            data = preloadedData
            effectiveMime = file.mime
        } else {
            guard let src = effectiveSource else {
                state.loadState = .failed(.connectionLost)
                return
            }
            let box = state
            do {
                let loaded = try await ChatFileReader.readAll(
                    file: file,
                    source: src,
                    limits: limits,
                    cwd: agentWorkingDirectory
                ) { fraction in
                    Task { @MainActor [weak box] in
                        guard let box else { return }
                        if case .loading = box.loadState {
                            box.loadState = .loading(progress: fraction)
                        }
                    }
                }
                data = loaded.data
                effectiveMime = loaded.mime
            } catch let error as ChatFileLoadError {
                state.loadState = .failed(error)
                return
            } catch {
                chatFileViewerLog.warning("readAll failed: \(String(describing: error), privacy: .public)")
                state.loadState = .failed(ChatFileLoadError.from(error))
                return
            }
        }

        guard !Task.isCancelled else { return }
        state.rawBytes = data
        await routeLoadedBytes(data, mime: effectiveMime)
    }

    @MainActor
    private func loadDelimitedTable() async {
        let filename = file.filename
        let activeLimits = limits
        if let preloadedData {
            do {
                let (doc, text) = try await Task.detached(priority: .userInitiated) {
                    let parsed = try ChatTableParser.parseDelimited(
                        data: preloadedData,
                        filename: filename,
                        limits: activeLimits
                    )
                    return (parsed, String(decoding: preloadedData, as: UTF8.self))
                }.value
                guard !Task.isCancelled else { return }
                state.rawBytes = preloadedData
                state.loadState = .sheet(doc, rawText: text)
            } catch let error as ChatFileLoadError {
                state.rawBytes = preloadedData
                state.loadState = .failed(error)
            } catch {
                chatFileViewerLog.warning("preloaded table parse failed: \(String(describing: error), privacy: .public)")
                state.rawBytes = preloadedData
                state.loadState = .failed(.corrupted(""))
            }
            return
        }

        guard let src = effectiveSource else {
            state.loadState = .failed(.connectionLost)
            return
        }
        let box = state
        do {
            let preview = try await ChatFileReader.readTablePreview(
                file: file,
                source: src,
                limits: limits,
                cwd: agentWorkingDirectory
            ) { fraction in
                Task { @MainActor [weak box] in
                    guard let box else { return }
                    if case .loading = box.loadState {
                        box.loadState = .loading(progress: fraction)
                    }
                }
            }
            guard !Task.isCancelled else { return }
            if !preview.truncatedBySize {
                state.rawBytes = Data(preview.previewText.utf8)
            }
            state.loadState = .sheet(preview.document, rawText: preview.previewText)
        } catch let error as ChatFileLoadError {
            state.loadState = .failed(error)
        } catch {
            chatFileViewerLog.warning("readTablePreview failed: \(String(describing: error), privacy: .public)")
            state.loadState = .failed(ChatFileLoadError.from(error))
        }
    }

    @MainActor
    private func loadStreamedPDF(source src: any ChatFileRangeSource) async {
        let filename = file.filename
        let box = state
        do {
            let url = try await Task.detached(priority: .userInitiated) {
                try ChatFileTempStore.makeTempURL(filename: filename)
            }.value
            _ = try await ChatFileReader.streamToFile(
                file: file,
                source: src,
                destinationURL: url,
                limits: limits,
                cwd: agentWorkingDirectory
            ) { fraction in
                Task { @MainActor [weak box] in
                    guard let box else { return }
                    if case .loading = box.loadState {
                        box.loadState = .loading(progress: fraction)
                    }
                }
            }
            guard !Task.isCancelled else {
                ChatFileTempStore.discard(url)
                return
            }
            state.stagedURL = url
            state.loadState = .pdfFile(url)
        } catch let error as ChatFileLoadError {
            state.loadState = .failed(error)
        } catch {
            chatFileViewerLog.warning("streamToFile failed: \(String(describing: error), privacy: .public)")
            state.loadState = .failed(ChatFileLoadError.from(error))
        }
    }

    @MainActor
    private func routeLoadedBytes(_ data: Data, mime: String) async {
        switch file.kind {
        case .pdf:
            state.loadState = .pdf(data)

        case .sheet:
            if ChatFileKind.isDelimitedTable(path: file.path, mime: mime) {
                let filename = file.filename
                let activeLimits = limits
                do {
                    let (doc, text) = try await Task.detached(priority: .userInitiated) {
                        let parsed = try ChatTableParser.parseDelimited(
                            data: data,
                            filename: filename,
                            limits: activeLimits
                        )
                        return (parsed, String(decoding: data, as: UTF8.self))
                    }.value
                    guard !Task.isCancelled else { return }
                    state.loadState = .sheet(doc, rawText: text)
                } catch let error as ChatFileLoadError {
                    state.loadState = .failed(error)
                } catch {
                    chatFileViewerLog.warning("table parse failed: \(String(describing: error), privacy: .public)")
                    state.loadState = .failed(.corrupted(""))
                }
            } else {
                await stageForQuickLook(data)
            }

        case .document, .slides:
            await stageForQuickLook(data)

        case .image:
            if ChatFileKind.isSVG(path: file.path, mime: mime) {
                let text = String(decoding: data, as: UTF8.self)
                guard let sanitized = SVGDiagram.sanitize(text) else {
                    state.loadState = .failed(.corrupted("This SVG file is malformed and could not be rendered safely."))
                    return
                }
                let encoded = Data(sanitized.svg.utf8).base64EncodedString()
                let wrapper = """
                <!doctype html>
                <html><head><meta name="viewport" content="width=device-width,initial-scale=1">
                <style>body{margin:0;padding:16px;background:#13162A;display:grid;place-items:center;min-height:100vh;box-sizing:border-box;}img{width:100%;height:auto;display:block;}</style>
                </head><body><img src="data:image/svg+xml;base64,\(encoded)" alt="SVG diagram"></body></html>
                """
                state.loadState = .svg(sanitizedHTML: wrapper)
                controls = []
            } else {
                state.loadState = .rasterImage(data)
                publishImageControls()
            }

        case .page:
            state.loadState = .interactivePage

        case .text:
            let text = String(decoding: data, as: UTF8.self)
            let ext = file.fileExtension
            if ext == "md" || ext == "markdown" || ext == "mdx" {
                state.loadState = .markdown(text)
                publishMarkdownControls(text: text)
            } else {
                state.loadState = .sourceCode(text)
                publishSourceControls(text: text)
            }

        case .audio, .video, .archive, .other:
            state.loadState = .unsupported(message: "This file cannot be previewed here.")
        }
    }

    @MainActor
    private func stageForQuickLook(_ data: Data) async {
        let filename = file.filename
        do {
            let url = try await Task.detached(priority: .userInitiated) {
                try ChatFileTempStore.writeTemp(data: data, filename: filename)
            }.value
            guard !Task.isCancelled else {
                ChatFileTempStore.discard(url)
                return
            }
            state.stagedURL = url
            state.loadState = .quickLook(url)
        } catch {
            chatFileViewerLog.warning("stageForQuickLook failed: \(String(describing: error), privacy: .public)")
            state.loadState = .failed(ChatFileLoadError.from(error))
        }
    }

    // MARK: - Controls Publishing

    @MainActor
    private func refreshTextModeControls() {
        switch state.loadState {
        case .markdown(let text):
            publishMarkdownControls(text: text)
        case .sourceCode(let text):
            publishSourceControls(text: text)
        default:
            break
        }
    }

    @MainActor
    private func publishImageControls() {
        let box = state
        let pct = Int((box.imageZoom * 100).rounded())
        controls = [
            ViewerControl(
                id: "image-zoom-out",
                label: "Zoom out",
                icon: "minus.magnifyingglass",
                disabled: box.imageZoom <= 1
            ) { [weak box] in
                guard let box else { return }
                box.imageZoom = max(1, box.imageZoom / 1.5)
            },
            ViewerControl(
                id: "image-zoom-value",
                label: "Zoom \(pct)%",
                icon: "",
                value: "\(pct)%"
            ) { [weak box] in
                guard let box else { return }
                box.imageZoom = box.imageZoom > 1 ? 1 : 2
            },
            ViewerControl(
                id: "image-zoom-in",
                label: "Zoom in",
                icon: "plus.magnifyingglass",
                disabled: box.imageZoom >= 4
            ) { [weak box] in
                guard let box else { return }
                box.imageZoom = min(4, box.imageZoom * 1.5)
            },
        ]
    }

    @MainActor
    private func publishMarkdownControls(text: String) {
        let box = state
        controls = [
            ViewerControl(
                id: "md-mode",
                label: box.showSource ? "Rendered" : "Raw",
                icon: box.showSource ? "doc.richtext" : "chevron.left.forwardslash.chevron.right",
                value: box.showSource ? "Rendered" : "Raw"
            ) { [weak box] in
                box?.showSource.toggle()
            },
            ViewerControl(
                id: "md-copy",
                label: "Copy text",
                icon: "doc.on.doc"
            ) {
                CopiedCommandReceipt.shared.record(text)
            },
        ]
    }

    @MainActor
    private func publishSourceControls(text: String) {
        let box = state
        controls = [
            ViewerControl(
                id: "code-wrap",
                label: box.wrapLines ? "No wrap" : "Wrap lines",
                icon: "arrow.turn.down.left",
                value: box.wrapLines ? "Wrapped" : nil
            ) { [weak box] in
                box?.wrapLines.toggle()
            },
            ViewerControl(
                id: "code-copy",
                label: "Copy code",
                icon: "doc.on.doc"
            ) {
                CopiedCommandReceipt.shared.record(text)
            },
        ]
    }

    // MARK: - Save & Share

    private var exportContentType: UTType {
        if let ut = UTType(filenameExtension: file.fileExtension) {
            return ut
        }
        return .data
    }

    private func triggerSave() {
        guard !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory) else { return }
        if state.rawBytes != nil {
            state.showExporter = true
        } else if let stagedURL = state.stagedURL {
            Task {
                if let mapped = try? await Task.detached(priority: .userInitiated, operation: {
                    try Data(contentsOf: stagedURL, options: .mappedIfSafe)
                }).value {
                    state.rawBytes = mapped
                    state.showExporter = true
                } else {
                    await downloadForExport(share: false)
                }
            }
        } else {
            Task { await downloadForExport(share: false) }
        }
    }

    private func triggerShare() {
        guard !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory) else { return }
        if shareURL() != nil {
            state.showShareSheet = true
        } else {
            Task { await downloadForExport(share: true) }
        }
    }

    private func shareURL() -> URL? {
        if let stagedURL = state.stagedURL { return stagedURL }
        guard let rawBytes = state.rawBytes else { return nil }
        if let url = try? ChatFileTempStore.writeTemp(data: rawBytes, filename: file.filename) {
            state.stagedURL = url
            return url
        }
        return nil
    }

    @MainActor
    private func downloadForExport(share: Bool) async {
        guard !ChatFile.isBlockedSecretOrHiddenPath(file.path, cwd: agentWorkingDirectory) else {
            state.exportError = ChatFileLoadError.secretFileNotAllowed.errorDescription
            return
        }
        guard let src = effectiveSource else {
            state.exportError = "No host connection is available to download this file."
            return
        }
        do {
            let loaded = try await ChatFileReader.readAll(
                file: file,
                source: src,
                limits: limits,
                validate: false,
                cwd: agentWorkingDirectory
            )
            state.rawBytes = loaded.data
            if share {
                if shareURL() != nil {
                    state.showShareSheet = true
                } else {
                    state.exportError = "Could not prepare this file to share."
                }
            } else {
                state.showExporter = true
            }
        } catch let error as ChatFileLoadError {
            state.exportError = error.errorDescription ?? "This file could not be saved."
        } catch {
            chatFileViewerLog.warning("downloadForExport failed: \(String(describing: error), privacy: .public)")
            state.exportError = ChatFileLoadError.plainMessage(for: error, fallback: "This file could not be saved.")
        }
    }

    private func cleanupTempFile() {
        if let url = state.stagedURL {
            ChatFileTempStore.discard(url)
            state.stagedURL = nil
        }
    }
}

// MARK: - Internal Subviews (Image & Code)

private struct ChatFileRasterImageView: View {
    let data: Data
    @Binding var zoom: CGFloat
    var onDecodeFailure: () -> Void

    @State private var image: UIImage?
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            if let image {
                let scale = min(4, max(1, zoom * magnification))
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(
                            width: proxy.size.width * scale,
                            height: proxy.size.height * scale
                        )
                }
                .simultaneousGesture(
                    MagnifyGesture()
                        .updating($magnification) { value, state, _ in
                            state = value.magnification
                        }
                        .onEnded { value in
                            zoom = min(4, max(1, zoom * value.magnification))
                        }
                )
                .onTapGesture(count: 2) {
                    zoom = zoom > 1 ? 1 : 2
                }
                .accessibilityIdentifier("chat-file-image-view")
            } else {
                ProgressView()
                    .tint(Palette.brand)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: data.count) {
            let decoded = await Self.decodeBounded(data)
            if let decoded {
                image = decoded
            } else {
                onDecodeFailure()
            }
        }
    }

    private nonisolated static func decodeBounded(_ data: Data) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }
}

private struct ChatFileCodeView: View {
    let text: String
    let language: CodeLanguage?
    let wrap: Bool
    @State private var highlighted: AttributedString?

    var body: some View {
        let palette = ChatPalette.current
        let shown = SourceDisplayText(text).text
        ScrollView(wrap ? .vertical : [.horizontal, .vertical]) {
            Group {
                if let highlighted {
                    Text(highlighted)
                } else {
                    Text(verbatim: shown)
                }
            }
            .font(GramType.code)
            .lineSpacing(GramType.codeLineSpacing)
            .foregroundStyle(Color(hex: palette.codeText))
            .textSelection(.enabled)
            .fixedSize(horizontal: !wrap, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.Space.screenInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(hex: palette.codeBackground))
        .accessibilityIdentifier("chat-file-code-view")
        .task(id: palette) {
            guard let language, shown.utf8.count <= 200_000 else { return }
            let result = await ChatCodeHighlights.highlight(.init(code: shown, language: language, palette: palette))
            if !Task.isCancelled { highlighted = result }
        }
    }
}
