import HerdrKit
import ImageIO
import SwiftUI
import UIKit

/// The host gives each snapshot its own identity, including when reloading the same path.
struct ChatFilePreview: View {
    let path: String
    let data: Data
    var isLoading: Bool = false
    var onSave: (() -> Void)? = nil
    var onShare: (() -> Void)? = nil
    var onReload: (() -> Void)? = nil
    @State private var raw = false
    @State private var phone = false
    @State private var wrap = false
    @State private var width: CGFloat = 0
    @State private var imageZoom: CGFloat = 1
    @State private var imagePixelSize: (width: Int, height: Int)?

    static var imageExtensions: Set<String> { ChatPreviewKind.imageExtensions }
    private var ext: String { ChatPreviewKind.fileExtension(for: path) }
    private var kind: ChatPreviewKind { ChatPreviewKind.classify(path: path) }
    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }
    private var canNarrow: Bool { width >= DesignTokens.Size.sidebarMin + 2 * DesignTokens.Space.screenInset }

    var body: some View {
        VStack(spacing: 0) {
            if kind.showsBrowserBar {
                htmlBrowserBar
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }
            stage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            footerBar
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    private var scriptNoticeBanner: some View {
        let savePhrase: String = {
            switch (onSave != nil, onShare != nil) {
            case (true, true): return "Save or share it to open it in your browser."
            case (true, false): return "Save it to open it in your browser."
            case (false, true): return "Share it to open it in your browser."
            case (false, false): return "Save it to open it in your browser."
            }
        }()
        return HStack(spacing: DesignTokens.Space.stackMedium) {
            Text("This page has scripts, which are off here, so parts may be missing. \(savePhrase)")
                .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if let onSave {
                Button("Save", action: onSave)
                    .buttonStyle(.capsule(.plain, .compact))
                    .accessibilityIdentifier("chat-preview-script-save")
            }
            if let onShare {
                Button("Share", action: onShare)
                    .buttonStyle(.capsule(.plain, .compact))
                    .accessibilityIdentifier("chat-preview-script-share")
            }
        }
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .padding(.vertical, DesignTokens.Space.stackMedium)
        .background(Palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-preview-script-notice")
    }

    @ViewBuilder private var stage: some View {
        if data.isEmpty {
            Text("Empty file")
                .font(Typography.app(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if kind == .image {
            ChatFileImage(data: data, zoom: $imageZoom, pixelSize: $imagePixelSize)
        } else {
            let text = String(decoding: data, as: UTF8.self)
            if raw || kind == .source {
                ChatFileSource(text: text, language: CodeLanguage(fence: ext), wrap: wrap)
            } else if kind == .html {
                // Never inherit the Gram JavaScript opt-in for files mentioned in chat.
                let usePhoneFrame = phone && kind.showsViewportToggle(isPhone: isPhone, canNarrow: canNarrow)
                VStack(spacing: 0) {
                    if WebViewPolicy.hasScriptTag(text) {
                        scriptNoticeBanner
                    }
                    HtmlWebView(html: text, allowsJavaScript: false)
                        .frame(width: usePhoneFrame ? DesignTokens.Size.sidebarMin : nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("chat-preview-page")
                }
            } else {
                ScrollView {
                    ChatMarkdownView(markdown: text, parseImages: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(DesignTokens.Space.screenInset)
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// Browser controls (reload, URL pill, optional iPad viewport toggle, source toggle)
    /// rendered strictly for HTML previews (3C). Never shown for Markdown, code, or images.
    private var htmlBrowserBar: some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            if let onReload {
                Button(action: onReload) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Reload file")
                .disabled(isLoading)
            }

            Text(path)
                .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(Palette.groundMachine, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Palette.hairlineQuiet, lineWidth: DesignTokens.Size.hairline)
                )
                .accessibilityIdentifier("chat-preview-path")

            if kind.showsViewportToggle(isPhone: isPhone, canNarrow: canNarrow) {
                HStack(spacing: 2) {
                    viewportButton(icon: "desktopcomputer", label: "Full width", active: !phone) { phone = false }
                    viewportButton(icon: "iphone", label: "Phone", active: phone) { phone = true }
                }
                .padding(2)
                .background(Palette.groundMachine, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Palette.hairlineQuiet, lineWidth: DesignTokens.Size.hairline)
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("chat-preview-viewport-toggle")
            }

            Button { raw.toggle() } label: {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(raw ? Palette.text : Palette.textDim)
                    .frame(width: 26, height: 26)
                    .background(raw ? Palette.surfaceRaised : .clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(raw ? "Page" : "Code")
            .accessibilityAddTraits(raw ? .isSelected : [])
            .accessibilityIdentifier("chat-preview-source-toggle")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .padding(.top, DesignTokens.Space.stackSmall)
        .padding(.bottom, DesignTokens.Space.stackMedium)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-preview-browser-bar")
    }

    private func viewportButton(icon: String, label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? Palette.text : Palette.textDim)
                .frame(width: 26, height: 22)
                .background(active ? Palette.surfaceRaised : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    /// Quiet contextual footer bar for every content type (3C).
    private var footerBar: some View {
        let text = kind == .image ? "" : String(decoding: data, as: UTF8.self)
        return HStack(spacing: DesignTokens.Space.stackMedium) {
            Text(footerStatus(text: text))
                .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            footerActions(text: text)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-preview-footer")
    }

    private func footerStatus(text: String) -> String {
        switch kind {
        case .html:
            let usePhone = phone && kind.showsViewportToggle(isPhone: isPhone, canNarrow: canNarrow)
            return ChatPreviewFooter.htmlStatus(isPhone: isPhone, isPhoneViewport: usePhone, isRaw: raw)
        case .markdown:
            return ChatPreviewFooter.markdownStatus(text: text)
        case .source:
            return ChatPreviewFooter.sourceStatus(path: path, text: text)
        case .image:
            return ChatPreviewFooter.imageStatus(
                path: path,
                pixelWidth: imagePixelSize?.width,
                pixelHeight: imagePixelSize?.height,
                byteCount: data.count
            )
        }
    }

    @ViewBuilder private func footerActions(text: String) -> some View {
        HStack(spacing: 4) {
            switch kind {
            case .html:
                if raw && !data.isEmpty {
                    wrapButton
                    copyButton(text)
                }
            case .markdown:
                if raw && !data.isEmpty {
                    wrapButton
                    copyButton(text)
                }
                if !data.isEmpty {
                    Button { raw.toggle() } label: {
                        Text(raw ? "Rendered" : "Raw")
                            .font(Typography.app(DesignTokens.Text.CardSubtitle.size, .medium))
                            .foregroundStyle(Palette.textDim)
                            .padding(.horizontal, 6)
                            .frame(height: 26)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("chat-preview-mode-toggle")
                }
                footerReloadButton
            case .source:
                if !data.isEmpty {
                    wrapButton
                    copyButton(text)
                }
                footerReloadButton
            case .image:
                if imagePixelSize != nil {
                    Button { imageZoom = imageZoom > 1 ? 1 : 2 } label: {
                        Text("\(Int((imageZoom * 100).rounded()))%")
                            .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                            .foregroundStyle(Palette.textDim)
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .frame(height: 26)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(imageZoom > 1 ? "Reset zoom" : "Zoom in")
                }
                footerReloadButton
            }
        }
    }

    private var wrapButton: some View {
        Button { wrap.toggle() } label: {
            Image(systemName: "arrow.turn.down.left")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(wrap ? Palette.text : Palette.textDim)
                .frame(width: 26, height: 26)
                .background(wrap ? Palette.surfaceRaised : .clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Wrap lines")
        .accessibilityAddTraits(wrap ? .isSelected : [])
    }

    private func copyButton(_ text: String) -> some View {
        let copied = CopiedCommandReceipt.shared.text == text
        return Button { CopiedCommandReceipt.shared.record(text) } label: {
            Text(copied ? "Copied" : "Copy")
                .font(Typography.app(DesignTokens.Text.CardSubtitle.size, .medium))
                .foregroundStyle(copied ? Palette.text : Palette.textDim)
                .padding(.horizontal, 6)
                .frame(height: 26)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Copy source")
    }

    @ViewBuilder private var footerReloadButton: some View {
        if let onReload {
            Button(action: onReload) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Reload file")
            .disabled(isLoading)
        }
    }
}

private struct ChatFileSource: View {
    let language: CodeLanguage?
    let wrap: Bool
    /// Copy in the controls takes the whole file; this is only what is drawn.
    let text: String
    @State private var highlighted: AttributedString?

    @MainActor init(text: String, language: CodeLanguage?, wrap: Bool) {
        self.language = language
        self.wrap = wrap
        self.text = Self.shown(text)
    }

    /// The parent rebuilds this view on every wrap, raw or Copy change; the cut scans the
    /// whole file, so the last result is kept. Comparing a string with itself is O(1).
    @MainActor private static var last: (source: String, shown: String)?

    @MainActor private static func shown(_ source: String) -> String {
        if let last, last.source == source { return last.shown }
        let shown = SourceDisplayText(source).text
        last = (source, shown)
        return shown
    }

    var body: some View {
        let palette = ChatPalette.current
        ScrollView(wrap ? .vertical : [.horizontal, .vertical]) {
            Group {
                if let highlighted { Text(highlighted) }
                else { Text(verbatim: text) }
            }
            .font(GramType.code).lineSpacing(GramType.codeLineSpacing)
            .foregroundStyle(Color(hex: palette.codeText))
            .textSelection(.enabled)
            .fixedSize(horizontal: !wrap, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.Space.screenInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(hex: palette.codeBackground))
        .accessibilityIdentifier("chat-preview-source")
        .task(id: palette) {
            guard let language, text.utf8.count <= 200_000 else { return }
            let value = await ChatCodeHighlights.highlight(.init(code: text, language: language, palette: palette))
            if !Task.isCancelled { highlighted = value }
        }
    }
}

private struct ChatFileImage: View {
    let data: Data
    @Binding var zoom: CGFloat
    @Binding var pixelSize: (width: Int, height: Int)?
    @State private var image: UIImage?
    @State private var failed = false
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            if let image {
                let scale = min(4, max(1, zoom * magnification))
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(width: proxy.size.width * scale, height: proxy.size.height * scale)
                }
                .simultaneousGesture(MagnifyGesture()
                    .updating($magnification) { value, state, _ in state = value.magnification }
                    .onEnded { zoom = min(4, max(1, zoom * $0.magnification)) })
                .onTapGesture(count: 2) { zoom = zoom > 1 ? 1 : 2 }
            } else if failed {
                Text("Could not decode image.").foregroundStyle(Palette.textDim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task {
            let decoded = await Self.thumbnail(data)
            image = decoded.image
            pixelSize = decoded.pixelSize
            failed = decoded.image == nil
        }
    }

    // A small compressed file can expand to a very large bitmap. Never fall back to
    // decoding the full-resolution image if the bounded thumbnail fails.
    nonisolated private static func thumbnail(_ data: Data) async -> (image: UIImage?, pixelSize: (width: Int, height: Int)?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return (nil, nil) }
        var size: (width: Int, height: Int)?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int,
           let h = props[kCGImagePropertyPixelHeight] as? Int,
           w > 0, h > 0 {
            size = (w, h)
        }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 4096]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return (nil, size)
        }
        if size == nil {
            size = (cgImage.width, cgImage.height)
        }
        return (UIImage(cgImage: cgImage), size)
    }
}
