import HerdrKit
import SwiftUI

private struct ChatLinksFilesKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Only owner chats link filenames. Rows depend on this flag, not the pane's
    /// action closure, which changes whenever the composer redraws.
    var chatLinksFiles: Bool {
        get { self[ChatLinksFilesKey.self] }
        set { self[ChatLinksFilesKey.self] = newValue }
    }
}

private struct ChatInsideCardKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The markdown stands in a bordered card: what it would draw as a card of its own is a plain
    /// raised block there, so that no outline stands in an outline.
    var chatInsideCard: Bool {
        get { self[ChatInsideCardKey.self] }
        set { self[ChatInsideCardKey.self] = newValue }
    }
}

extension View {
    func chatBlockCard(_ shape: RoundedRectangle, line: Color) -> some View {
        modifier(ChatBlockCard(shape: shape, line: line))
    }
}

private struct ChatBlockCard: ViewModifier {
    let shape: RoundedRectangle
    let line: Color
    @Environment(\.chatInsideCard) private var insideCard

    func body(content: Content) -> some View {
        content
            .environment(\.chatInsideCard, true)
            .background(insideCard ? Palette.surfaceRaised : Palette.surface, in: shape)
            .overlay(shape.strokeBorder(insideCard ? Color.clear : line, lineWidth: 1))
    }
}

/// An omp reply drawn as native SwiftUI, like the Claude and ChatGPT apps: no bubble, 16 pt
/// Geist on 23 pt lines, with paragraphs, lists, headings, inline code, fenced code and
/// tables. HerdrKit's `ChatMarkdown` splits the blocks; inline styling uses Foundation's
/// inline markdown so bold, italic, code and links stay inside one wrapping `Text`.
struct ChatMarkdownView: View {
    let markdown: String
    /// `.thought` draws an expanded thought: the same blocks, a step smaller and dimmer;
    /// `.context` draws an ask form's context, smaller again to sit inside the form card.
    var tone: ChatMarkdownTone = .reply
    /// When true (ONLY on assistant `Reply` rows), validated local image references emit
    /// `.image(path:alt:)` blocks drawn by `ChatReplyImageView`.
    var parseImages: Bool = false

    /// Parsed once per `(text, parseImages)` (`ChatMarkdownCache`): a redraw of the same reply,
    /// or the same reply drawn again after it scrolled out of the drawn window, does not parse
    /// it again.
    private var blocks: [ChatMarkdownBlock] { ChatMarkdownCache.blocks(markdown, parseImages: parseImages) }

    var body: some View {
        ChatMarkdownBlocksView(blocks: blocks, tone: tone)
            .environment(\.chatReplyImageGallery, parseImages ? ChatMarkdownBlock.collectImages(in: blocks) : [])
    }
}

/// Parsed reply blocks stacked as native views; a block directive (callout, details, section)
/// draws its own blocks with another of these, in the same tone and text scale.
struct ChatMarkdownBlocksView: View {
    let blocks: [ChatMarkdownBlock]
    let tone: ChatMarkdownTone

    @Environment(\.chatTextScale) private var chatTextScale
    @Environment(\.chatLinksFiles) private var chatLinksFiles
    private var textScale: CGFloat { chatTextScale * tone.scale }
    private var dim: Bool { tone.dim }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: ChatMarkdownBlock) -> some View {
        switch block {
        case .paragraph(let text):
            ChatInlineText(markdown: text, size: 16 * textScale, dim: dim)
                .foregroundStyle(tone.ink)
                .lineSpacing(3 * textScale)
                .fixedSize(horizontal: false, vertical: true)
                .chatMathIdentifier(ChatInline.typesetsMath(text, size: 16 * textScale, dim: dim,
                                                            linkFiles: chatLinksFiles))
        case .heading(let level, let text):
            ChatInlineText(markdown: text, size: (level == 1 ? 23 : level == 2 ? 20 : 17) * textScale,
                           weight: .semibold, dim: dim)
                .foregroundStyle(dim ? tone.ink : Color(hex: ChatPalette.current.heading))
                .lineSpacing(2)
                .padding(.top, 4)
                .fixedSize(horizontal: false, vertical: true)
        case .list(_, _, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    listRow(item)
                }
            }
            .padding(.top, 2)
        case .code(let language, let code):
            GramCodeBlock(code: code, language: language, textScale: textScale, syntax: .current)
        case .diagram(let kind, let source):
            ChatMermaidView(source: source, kind: kind)
        case .math(let source):
            ChatMathBlock(source: source, tone: tone)
        case .image(let path, let alt):
            ChatReplyImageView(path: path, alt: alt)
        case .webImage(let address, let alt):
            ChatWebImageView(address: address, alt: alt)
        case .table(let header, let rows):
            ChatMarkdownTable(header: header, rows: rows,
                              style: .chat(tone: tone, textScale: textScale, linkFiles: chatLinksFiles))
        case .quote(let text):
            ChatInlineText(markdown: text, size: 15.5 * textScale, dim: dim)
                .foregroundStyle(Palette.textDim)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 12)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Palette.hairline).frame(width: 2)
                }
        case .rule:
            Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.vertical, 4)
        case .callout(let kind, let title, let body):
            ChatCalloutCard(kind: kind, title: title, blocks: body, tone: tone)
        case .details(let title, let body):
            ChatDetailsBlock(title: title, blocks: body, tone: tone)
        case .section(let title, let body):
            VStack(alignment: .leading, spacing: 8) {
                if let title {
                    ChatInlineText(markdown: title, size: 16 * textScale, weight: .semibold, dim: dim)
                        .foregroundStyle(tone.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ChatMarkdownBlocksView(blocks: body, tone: tone)
            }
        case .chart(let chart):
            ChatChartView(chart: chart, tone: tone)
        case .stats(let title, let items):
            ChatStatsView(title: title, items: items, tone: tone)
        case .steps(let title, let items):
            ChatStepsView(title: title, items: items, tone: tone)
        case .tree(let title, let items):
            ChatTreeView(title: title, items: items, tone: tone)
        }
    }

    private func listRow(_ item: ChatMarkdownListItem) -> some View {
        HStack(alignment: item.text.isEmpty && !item.images.isEmpty ? .top : .firstTextBaseline, spacing: 10) {
            Group {
                if let checked = item.checked {
                    Image(systemName: checked ? "checkmark.square" : "square")
                        .font(.system(size: 13 * textScale, weight: .medium))
                } else {
                    Text(item.marker).font(Typography.app(16 * textScale))
                }
            }
            .foregroundStyle(tone.marker)
            .frame(minWidth: 10, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                if !item.text.isEmpty {
                    ChatInlineText(markdown: item.text, size: 16 * textScale, dim: dim)
                        .foregroundStyle(tone.ink)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(item.images.enumerated()), id: \.offset) { _, image in
                    switch image.source {
                    case .local(let path): ChatReplyImageView(path: path, alt: image.alt)
                    case .web(let address): ChatWebImageView(address: address, alt: image.alt)
                    }
                }
            }
        }
        .padding(.leading, CGFloat(item.depth) * 18 + 20)
    }
}

/// A `:::note`/`:::warning`/… callout: a neutral card like the code block and table (hairline
/// border, raised surface, tile radius; no per-kind colour, owner rule), its kind's symbol in
/// the dim ink, its title semibold, then its blocks.
struct ChatCalloutCard: View {
    let kind: String
    let title: String
    let blocks: [ChatMarkdownBlock]
    let tone: ChatMarkdownTone

    @Environment(\.chatTextScale) private var chatTextScale
    private var textScale: CGFloat { chatTextScale * tone.scale }
    private static let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)

    static func symbol(_ kind: String) -> String {
        switch kind {
        case "tip": "lightbulb"
        case "important": "exclamationmark.bubble"
        case "warning": "exclamationmark.triangle"
        case "caution": "exclamationmark.octagon"
        case "insight": "sparkles"
        default: "info.circle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Self.symbol(kind))
                    .font(.system(size: 14 * textScale, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .accessibilityHidden(true)
                ChatInlineText(markdown: title, size: 16 * textScale, weight: .semibold, dim: tone.dim)
                    .foregroundStyle(tone.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !blocks.isEmpty {
                ChatMarkdownBlocksView(blocks: blocks, tone: tone)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatBlockCard(Self.shape, line: Palette.hairline)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-markdown-callout-\(kind)")
    }
}

/// A `:::details` block: its title as a tappable summary with a chevron, collapsed until
/// tapped (per view, not persisted).
struct ChatDetailsBlock: View {
    let title: String
    let blocks: [ChatMarkdownBlock]
    let tone: ChatMarkdownTone

    @State private var expanded = false
    @Environment(\.chatTextScale) private var chatTextScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var textScale: CGFloat { chatTextScale * tone.scale }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                    expanded.toggle()
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10 * textScale, weight: .bold))
                        .foregroundStyle(Palette.textDim)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    ChatInlineText(markdown: title, size: 16 * textScale, weight: .semibold, dim: tone.dim, linkFiles: false)
                        .foregroundStyle(tone.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("chat-markdown-details")
            if expanded {
                ChatMarkdownBlocksView(blocks: blocks, tone: tone)
                    .padding(.leading, 18 * textScale)
            }
        }
    }
}

/// How a markdown body is drawn: a reply in the chat's ink, or an expanded thought, which
/// must read as the agent's aside and not as its answer: the secondary ink and one type step
/// smaller (16 pt body → 15 pt), inline code and lists included. An ask form's context is
/// drawn like a thought at the card's 14 pt, under the question it introduces.
enum ChatMarkdownTone: Equatable {
    case reply
    case bubble
    case thought
    case context

    var dim: Bool { self == .thought || self == .context }
    var ink: Color { dim ? Palette.textDim : Palette.text }
    /// List markers and checkboxes: one tier under the text.
    var marker: Color { dim ? Palette.textFaint : Palette.textDim }
    var scale: CGFloat {
        switch self {
        case .reply: 1
        case .bubble, .thought: 15.0 / 16.0
        case .context: 14.0 / 16.0
        }
    }
}

/// Visual configuration for `ChatMarkdownTable`, shared by Chat and Gram bubbles.
struct MarkdownTableStyle {
    let minColumnWidth: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let cornerRadius: CGFloat
    let headerBackground: Color
    let borderColor: Color
    let dividerColor: Color
    let headerInk: Color
    let bodyInk: Color
    let gainInk: Color
    let accessibilityIdentifier: String
    /// A cell's text drawn at most the given width (its column's, padding excluded).
    let headerText: @MainActor (String, CGFloat) -> Text
    let numberText: @MainActor (String, CGFloat) -> Text
    let bodyText: @MainActor (String, CGFloat) -> Text
    /// Whether a body cell's formulas are all typeset (`chatMathIdentifier`).
    let bodyTypesetsMath: @MainActor (String) -> Bool
    /// The narrowest a cell's text fits in with its formulas at their readable floor
    /// (`ChatInline.minimumWidth`); 0 without formulas.
    let minimumTextWidth: @MainActor (String) -> CGFloat

    static func chat(tone: ChatMarkdownTone, textScale: CGFloat, linkFiles: Bool = false) -> MarkdownTableStyle {
        MarkdownTableStyle(
            minColumnWidth: 96 * textScale,
            horizontalPadding: 12,
            verticalPadding: 7,
            cornerRadius: DesignTokens.Radius.tile,
            headerBackground: Palette.surface,
            borderColor: Palette.hairline,
            dividerColor: Palette.hairlineQuiet,
            headerInk: Palette.textDim,
            bodyInk: tone.ink,
            gainInk: ChatStyle.ok,
            accessibilityIdentifier: "chat-markdown-table",
            headerText: { ChatInline.text($0, size: 13 * textScale, weight: .semibold, dim: tone.dim, maxWidth: $1, scrolls: true, linkFiles: linkFiles) },
            numberText: { ChatInline.text($0, size: 13.5 * textScale, dim: tone.dim, maxWidth: $1, scrolls: true, linkFiles: linkFiles) },
            bodyText: { ChatInline.text($0, size: 14.5 * textScale, dim: tone.dim, maxWidth: $1, scrolls: true, linkFiles: linkFiles) },
            bodyTypesetsMath: { ChatInline.typesetsMath($0, size: 14.5 * textScale, dim: tone.dim, linkFiles: linkFiles) },
            minimumTextWidth: { ChatInline.minimumWidth($0, size: 14.5 * textScale) }
        )
    }
}

/// Fit ordinary tables to the available width; scroll only when readable columns cannot fit.
struct ChatMarkdownTable: View {
    let header: [String]
    let rows: [[String]]
    let style: MarkdownTableStyle
    private let columns: Int
    @State private var viewportWidth: CGFloat = 0

    init(header: [String], rows: [[String]], style: MarkdownTableStyle) {
        self.header = header
        self.rows = rows
        self.style = style
        columns = max(1, rows.reduce(header.count) { max($0, $1.count) })
    }

    var body: some View {
        // A formula too wide even at its readable floor widens every column, so the table
        // scrolls instead of drawing it unreadably small.
        let formulaWidth = rows.joined().reduce(header.map(style.minimumTextWidth).max() ?? 0) {
            max($0, style.minimumTextWidth($1))
        }
        let cellWidth = max(style.minColumnWidth, floor(viewportWidth / CGFloat(columns)),
                            ceil(formulaWidth) + style.horizontalPadding * 2)
        let innerWidth = max(1, cellWidth - style.horizontalPadding * 2)
        let shape = RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        style.headerText(column < header.count ? header[column] : "", innerWidth)
                            .foregroundStyle(style.headerInk)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: innerWidth, alignment: .leading)
                            .padding(.horizontal, style.horizontalPadding)
                            .padding(.vertical, style.verticalPadding)
                    }
                }
                .background(style.headerBackground)
                ForEach(rows.indices, id: \.self) { index in
                    Rectangle().fill(style.dividerColor).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(0..<columns, id: \.self) { column in
                            cell(column < rows[index].count ? rows[index][column] : "", innerWidth: innerWidth)
                        }
                    }
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(style.borderColor, lineWidth: 1))
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(style.accessibilityIdentifier)
    }

    private func cell(_ value: String, innerWidth: CGFloat) -> some View {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        // A cell holding a formula (`$\frac{…}{…}$`) is text, not a price: body size, leading.
        let numeric = (trimmed.first.map { $0.isNumber || "+-−$".contains($0) } ?? false)
            && trimmed.contains(where: \.isNumber) && !ChatInline.hasMath(trimmed)
        return Group {
            if numeric {
                style.numberText(trimmed, innerWidth)
                    .monospacedDigit()
                    .foregroundStyle(trimmed.hasPrefix("+") ? style.gainInk : style.bodyInk)
            } else {
                style.bodyText(value, innerWidth)
                    .foregroundStyle(style.bodyInk)
                    .chatMathIdentifier(style.bodyTypesetsMath(value))
            }
        }
        .multilineTextAlignment(numeric ? .trailing : .leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: innerWidth, alignment: numeric ? .trailing : .leading)
        .padding(.horizontal, style.horizontalPadding)
        .padding(.vertical, style.verticalPadding)
    }
}

/// Parsed markdown kept by text, so a view drawn again for the same text does not parse it
/// again: reply blocks (`ChatMarkdownView`), Gram prose blocks (`GramTextPart`), and inline
/// styles (`ChatInline`, which a long chat calls hundreds of times per pass for the collapsed
/// thoughts alone). Each cache is bounded and starts over when full, so a long session cannot
/// grow it without end.
@MainActor
enum ChatMarkdownCache {
    private struct BlocksKey: Hashable {
        let markdown: String
        let parseImages: Bool
    }
    private static var blocksByText = BoundedCache<BlocksKey, [ChatMarkdownBlock]>(limit: 400)
    private static var gramBlocksByText = BoundedCache<String, [GramProseBlock]>(limit: 400)

    static func blocks(_ markdown: String, parseImages: Bool = false) -> [ChatMarkdownBlock] {
        blocksByText.value(for: BlocksKey(markdown: markdown, parseImages: parseImages)) {
            ChatMarkdown.blocks(markdown, parseImages: parseImages)
        }
    }

    static func gramProseBlocks(_ markdown: String) -> [GramProseBlock] {
        gramBlocksByText.value(for: markdown) { GramText.proseBlocks(markdown) }
    }

    struct BoundedCache<Key: Hashable, Value> {
        let limit: Int
        private var values: [Key: Value] = [:]

        init(limit: Int) { self.limit = limit }

        mutating func value(for key: Key, make: () -> Value) -> Value {
            if let value = values[key] { return value }
            let value = make()
            store(value, for: key)
            return value
        }

        func cached(_ key: Key) -> Value? { values[key] }

        mutating func store(_ value: Value, for key: Key) {
            if values.count >= limit { values.removeAll(keepingCapacity: true) }
            values[key] = value
        }
    }
}

/// Inline Markdown presentation choices shared between `ChatInline` and Gram's `GramInline`.
struct InlineMarkdownAppearance {
    let size: CGFloat
    let weight: Font.Weight
    let codeSizeOffset: CGFloat
    let codeBackground: Color
    let codeForeground: Color
    let linkForeground: Color
    let underlineLinks: Bool
}

@MainActor
enum ChatInline {
    private struct Key: Hashable {
        let markdown: String
        let size: CGFloat
        let weight: Font.Weight
        let dim: Bool
        let linkFiles: Bool
    }
    private struct PromptKey: Hashable {
        let text: String
        let size: CGFloat
    }
    private struct TextKey: Hashable {
        let style: Key
        /// Set only when a formula in the text is wider than it (`ChatMathRenderer.inline`).
        let maxWidth: CGFloat?
        /// A table cell: formulas stop shrinking at the readable floor.
        let scrolls: Bool
    }
    private static var cache = ChatMarkdownCache.BoundedCache<Key, AttributedString>(limit: 2000)
    private static var texts = ChatMarkdownCache.BoundedCache<TextKey, Text>(limit: 2000)
    private static var promptTexts = ChatMarkdownCache.BoundedCache<PromptKey, Text>(limit: 1000)
    private static var mathByText = ChatMarkdownCache.BoundedCache<String, (text: String, spans: [ChatMathSpan])?>(limit: 2000)

    /// The text's formulas (`ChatMath.protected`), found once per text.
    private static func math(_ markdown: String) -> (text: String, spans: [ChatMathSpan])? {
        mathByText.value(for: markdown) { ChatMath.protected(markdown) }
    }

    /// Whether the text holds a formula (`ChatMath`).
    static func hasMath(_ markdown: String) -> Bool { math(markdown) != nil }

    /// The narrowest width `markdown` fits in with no formula drawn below its readable floor
    /// (`ChatMath.minimumInlineFontSize` of `size`): its widest formula at that size, 0 without one.
    static func minimumWidth(_ markdown: String, size: CGFloat) -> CGFloat {
        guard let found = math(markdown) else { return 0 }
        let floor = CGFloat(ChatMath.minimumInlineFontSize(Double(size)))
        return found.spans.reduce(0) {
            max($0, ChatMathRenderer.rendered($1.source, display: $1.display, size: floor)?.width ?? 0)
        }
    }

    /// Whether the text holds a formula and `text` draws every one typeset rather than as its
    /// source (SwiftMath parsed it and the markdown kept its place).
    static func typesetsMath(_ markdown: String, size: CGFloat, weight: Font.Weight = .regular,
                             dim: Bool = false, linkFiles: Bool = false) -> Bool {
        guard let found = math(markdown),
              ChatMathText.pieces(styled(found.text, size: size, weight: weight, dim: dim, linkFiles: linkFiles),
                                  spans: found.spans) != nil
        else { return false }
        return found.spans.allSatisfy { ChatMathRenderer.rendered($0.source, display: $0.display, size: size) != nil }
    }

    /// `styled` as a `Text`, with each TeX formula in it (`ChatMath`: `$…$`, `\(…\)`, and
    /// `$$…$$`/`\[…\]` inside a line) drawn in place on the line's baseline at `size`
    /// (`ChatMathRenderer`). The markdown is parsed with each formula as one placeholder, so
    /// its LaTeX never reaches the markdown parser and emphasis around it still applies.
    /// With a formula, VoiceOver reads the text with each formula's LaTeX. A formula wider
    /// than `maxWidth`, the width the text is laid out in, is drawn smaller to fit; in a table
    /// cell (`scrolls`) no smaller than its readable floor, as the table scrolls instead. Kept
    /// per text, size, weight and tone like `styled`, and per width only when a formula overflows.
    static func text(_ markdown: String, size: CGFloat, weight: Font.Weight = .regular, dim: Bool = false,
                     maxWidth: CGFloat? = nil, scrolls: Bool = false, linkFiles: Bool = false) -> Text {
        let found = math(markdown)
        let fitWidth = maxWidth.flatMap { width in
            found?.spans.contains { ChatMathRenderer.overflows($0, size: size, maxWidth: width) } == true ? width : nil
        }
        let style = Key(markdown: markdown, size: size, weight: weight, dim: dim, linkFiles: linkFiles)
        return texts.value(for: TextKey(style: style, maxWidth: fitWidth, scrolls: fitWidth != nil && scrolls)) {
            guard let found,
                  let pieces = ChatMathText.pieces(styled(found.text, size: size, weight: weight, dim: dim, linkFiles: linkFiles),
                                                   spans: found.spans)
            else { return Text(styled(markdown, size: size, weight: weight, dim: dim, linkFiles: linkFiles)) }
            var result: Text?
            var label = ""
            for piece in pieces {
                let next: Text
                switch piece {
                case .text(let run):
                    next = Text(AttributedString(run))
                    label += String(run.characters)
                case .math(let span):
                    next = ChatMathRenderer.inline(span, size: size, weight: weight, maxWidth: fitWidth, scrolls: scrolls)
                    label += span.source
                }
                result = result.map { Text("\($0)\(next)") } ?? next
            }
            return (result ?? Text(verbatim: "")).accessibilityLabel(Text(verbatim: label))
        }
    }

    /// Plain user prompt text with local filenames linked when `linkFiles` is true, preserving
    /// visible text and avoiding web URLs, emails, and unsupported paths.
    static func promptText(_ text: String, size: CGFloat, linkFiles: Bool) -> Text {
        guard linkFiles else { return Text(text).font(Typography.app(size)) }
        return promptTexts.value(for: PromptKey(text: text, size: size)) {
            let spans = ChatFileLinks.scanSpans(text)
            guard !spans.isEmpty else { return Text(text).font(Typography.app(size)) }
            var attributed = AttributedString(text)
            attributed.font = Typography.app(size)
            let start = attributed.startIndex
            linkFilesInText(text, spans: spans, in: &attributed, from: start, color: Palette.working)
            return Text(attributed)
        }
    }

    private static func linkFilesInText(_ text: String, spans: [ChatFileSpan], in styled: inout AttributedString,
                                        from start: AttributedString.Index, color: Color) {
        var cursor = text.startIndex
        var position = start
        for span in spans {
            guard let url = ChatFileLinks.internalURL(for: span.path) else { continue }
            let lower = styled.characters.index(position, offsetBy: text.distance(from: cursor, to: span.range.lowerBound))
            let upper = styled.characters.index(lower, offsetBy: text.distance(from: span.range.lowerBound, to: span.range.upperBound))
            styled[lower..<upper].link = url
            styled[lower..<upper].foregroundColor = color
            styled[lower..<upper].underlineStyle = .single
            cursor = span.range.upperBound
            position = upper
        }
    }

    /// Inline markdown (bold, italic, `code`, links, strikethrough) as one attributed string
    /// in the app's fonts. Anything it cannot parse shows as the literal text. Kept per text,
    /// size, weight and tone (`ChatMarkdownCache`). `dim` (an expanded thought) draws inline
    /// code in the secondary ink like the text around it.
    static func styled(_ markdown: String, size: CGFloat, weight: Font.Weight = .regular,
                       dim: Bool = false, linkFiles: Bool = false) -> AttributedString {
        cache.value(for: Key(markdown: markdown, size: size, weight: weight, dim: dim, linkFiles: linkFiles)) {
            render(markdown, appearance: InlineMarkdownAppearance(
                size: size,
                weight: weight,
                codeSizeOffset: 2.5,
                codeBackground: Palette.surface,
                codeForeground: dim ? Palette.textDim : Palette.text,
                linkForeground: Palette.working,
                underlineLinks: false
            ), linkFiles: linkFiles)
        }
    }

    /// Parses inline Markdown with Foundation's inline parser and applies `appearance`.
    /// Always strips forged internal file-link URLs; when `linkFiles` is true, links local
    /// filenames in prose, single-line inline code, and local markdown links while preserving
    /// external web links.
    static func render(_ markdown: String, appearance: InlineMarkdownAppearance, linkFiles: Bool = false) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        var styled = (try? AttributedString(markdown: markdown, options: options)) ?? AttributedString(markdown)
        var scanTargets: [(range: Range<AttributedString.Index>, isCode: Bool)] = []

        for run in styled.runs {
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            if isCode {
                styled[run.range].font = Typography.machine(max(appearance.size - appearance.codeSizeOffset, 10))
                styled[run.range].backgroundColor = appearance.codeBackground
                styled[run.range].foregroundColor = appearance.codeForeground
            } else {
                var font = Typography.app(appearance.size, intent.contains(.stronglyEmphasized) ? .semibold : appearance.weight)
                if intent.contains(.emphasized) { font = font.italic() }
                styled[run.range].font = font
                if intent.contains(.strikethrough) { styled[run.range].strikethroughStyle = .single }
            }

            if let existingLink = run.link {
                if ChatFileLinks.isInternalURL(existingLink) {
                    // Reject forged internal URLs from markdown content.
                    styled[run.range].link = nil
                } else if linkFiles,
                          let normalized = ChatFileLinks.normalizeFilePath(existingLink.absoluteString, allowBare: true, fromLink: true),
                          let internalURL = ChatFileLinks.internalURL(for: normalized) {
                    styled[run.range].link = internalURL
                    styled[run.range].foregroundColor = appearance.linkForeground
                    styled[run.range].underlineStyle = .single
                } else {
                    styled[run.range].foregroundColor = appearance.linkForeground
                    if appearance.underlineLinks { styled[run.range].underlineStyle = .single }
                }
            } else if linkFiles {
                scanTargets.append((run.range, isCode))
            }
        }

        if linkFiles {
            for target in scanTargets {
                let runText = String(styled[target.range].characters)
                if target.isCode && (runText.contains("\n") || runText.contains("\r")) { continue }
                linkFilesInText(runText, spans: ChatFileLinks.scanSpans(runText), in: &styled,
                                from: target.range.lowerBound, color: appearance.linkForeground)
            }
        }

        return styled
    }
}

/// `ChatInline.text` laid out at the width it is offered, so an inline formula wider than that
/// is drawn smaller to fit instead of running past the column. Only a text holding a formula
/// is measured; any other is the plain `ChatInline.text`.
struct ChatInlineText: View {
    let markdown: String
    let size: CGFloat
    var weight: Font.Weight = .regular
    var dim: Bool = false
    var linkFiles: Bool? = nil

    @Environment(\.chatLinksFiles) private var chatLinksFiles
    @State private var width: CGFloat?

    private var linksEnabled: Bool { linkFiles ?? chatLinksFiles }

    var body: some View {
        if ChatInline.hasMath(markdown) {
            ChatInline.text(markdown, size: size, weight: weight, dim: dim,
                            maxWidth: width, linkFiles: linksEnabled)
                // The frame takes the offered width whatever the text's own, so the measure
                // never feeds back on a formula that is still too wide.
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        } else {
            ChatInline.text(markdown, size: size, weight: weight, dim: dim, linkFiles: linksEnabled)
        }
    }
}
