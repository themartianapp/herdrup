import HerdrKit
import ImageIO
import SwiftUI
import UIKit

/// The host gives each snapshot its own identity, including when reloading the same path.
struct ChatFilePreview: View {
    let path: String
    let data: Data
    @State private var raw = false
    @State private var phone = false
    @State private var wrap = false
    @State private var width: CGFloat = 0

    private enum Kind { case html, markdown, image, source }
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]
    private var ext: String { (path as NSString).pathExtension.lowercased() }
    private var kind: Kind {
        switch ext {
        case "htm", "html": .html
        case "markdown", "md", "mdx": .markdown
        default: Self.imageExtensions.contains(ext) ? .image : .source
        }
    }

    var body: some View {
        if data.isEmpty {
            Text("Empty file").foregroundStyle(Palette.textDim)
        } else if kind == .image {
            ChatFileImage(data: data)
        } else {
            let text = String(decoding: data, as: UTF8.self)
            VStack(spacing: 0) {
                controls(text)
                Divider()
                if raw || kind == .source {
                    ChatFileSource(text: text, language: CodeLanguage(fence: ext), wrap: wrap)
                } else if kind == .html {
                    // Never inherit the Gram JavaScript opt-in for files mentioned in chat.
                    HtmlWebView(html: text, allowsJavaScript: false)
                        .frame(width: phone && canNarrow ? DesignTokens.Size.sidebarMin : nil)
                        .accessibilityIdentifier("chat-preview-page")
                } else {
                    ScrollView {
                        ChatMarkdownView(markdown: text, parseImages: false)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(DesignTokens.Space.screenInset)
                            .textSelection(.enabled)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
    }

    private var canNarrow: Bool { width >= DesignTokens.Size.sidebarMin + 2 * DesignTokens.Space.screenInset }

    private func controls(_ text: String) -> some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            if kind != .source {
                Picker("Preview mode", selection: $raw) {
                    Text(kind == .html ? "Page" : "Read").tag(false)
                    Text(kind == .html ? "Code" : "Raw").tag(true)
                }
                .pickerStyle(.segmented).fixedSize()
            }
            Spacer(minLength: 0)
            if raw || kind == .source {
                Button { wrap.toggle() } label: {
                    Image(systemName: "arrow.turn.down.left").frame(width: DesignTokens.Size.topBarRow)
                }
                .accessibilityLabel("Wrap lines").accessibilityAddTraits(wrap ? .isSelected : [])
                .foregroundStyle(wrap ? Palette.brand : Palette.textDim)
                Button { CopiedCommandReceipt.shared.record(text) } label: {
                    Image(systemName: CopiedCommandReceipt.shared.text == text ? "checkmark" : "doc.on.doc")
                        .frame(width: DesignTokens.Size.topBarRow)
                }
                .accessibilityLabel("Copy source")
            } else if kind == .html && canNarrow {
                Button { phone.toggle() } label: {
                    Label(phone ? "Full width" : "Phone", systemImage: phone ? "arrow.left.and.right" : "iphone")
                }
            }
        }
        .buttonStyle(.plain)
        .font(Typography.app(DesignTokens.Text.PillDetail.size))
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .frame(minHeight: DesignTokens.Size.topBarRow)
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
    @State private var image: UIImage?
    @State private var failed = false
    @State private var zoom: CGFloat = 1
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
            } else {
                ProgressView()
            }
        }
        .task {
            image = await Self.thumbnail(data)
            failed = image == nil
        }
    }

    // A small compressed file can expand to a very large bitmap. Never fall back to
    // decoding the full-resolution image if the bounded thumbnail fails.
    nonisolated private static func thumbnail(_ data: Data) async -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 4096]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
