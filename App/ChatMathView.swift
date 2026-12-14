import HerdrKit
import SwiftMath
import SwiftUI
import UIKit

/// TeX formulas in chat replies, typeset natively by SwiftMath in `font.math` (Latin Modern
/// Math). HerdrKit's `ChatMath` finds them; this draws them as template images, so a formula
/// takes the ink of the text it sits in (`foregroundStyle`) and no colour is baked in.
///
/// Drawing is synchronous on purpose: an inline formula must be part of the paragraph when it
/// lays out, or the paragraph would reflow when the image arrives. CoreText typesets one in
/// about a millisecond, and each is drawn once per source, style and size (the cache below;
/// the `Text` that holds it is cached too, `ChatInline.text`), so scrolling back over a
/// reply draws nothing again and a streaming reply only draws the formula that just closed.
@MainActor
enum ChatMathRenderer {
    struct Rendered {
        /// A template image: tint it with the surrounding ink.
        let image: Image
        /// Distance from the image's bottom edge up to the formula's baseline.
        let baseline: CGFloat
        /// The image's width in points.
        let width: CGFloat
    }

    private struct Key: Hashable {
        let source: String
        let display: Bool
        let size: CGFloat
    }

    /// `nil` values record a formula SwiftMath cannot parse, so it is not tried again.
    private static var cache = ChatMarkdownCache.BoundedCache<Key, Rendered?>(limit: 600)
    private static let font = MathFont(rawValue: DesignTokens.Font.Math.swiftMath) ?? .latinModernFont

    /// The formula drawn at `size` points, display or text style; nil when it does not parse
    /// (the caller shows its source instead).
    static func rendered(_ source: String, display: Bool, size: CGFloat) -> Rendered? {
        cache.value(for: Key(source: source, display: display, size: size)) {
            draw(source, display: display, size: size)
        }
    }

    private static func draw(_ source: String, display: Bool, size: CGFloat) -> Rendered? {
        var math = MathImage(latex: ChatMath.typesetSource(source), fontSize: size, textColor: UIColor.black,
                             labelMode: display ? .display : .text, textAlignment: .left)
        math.font = font
        let (error, image, layout) = math.asImage()
        guard error == nil, let image, let layout, let cgImage = image.cgImage,
              image.size.width > 0, image.size.height > 0 else { return nil }
        // MathImage centres the ink vertically in the image, at least half the font size tall.
        let inked = max(layout.ascent + layout.descent, size / 2)
        let baseline = (image.size.height - inked) / 2 + layout.descent
        let drawn = Image(cgImage, scale: image.scale, orientation: .up, label: Text(verbatim: source))
            .renderingMode(.template)
        return Rendered(image: drawn, baseline: baseline, width: image.size.width)
    }

    /// A formula inside a line of text: its image on the line's baseline, or, if it does not
    /// parse, its source exactly as written in the text's font. Wider than `maxWidth` (the
    /// text's own width, when known), it is drawn smaller until it fits
    /// (`ChatMath.inlineFontSize`): an image inside a `Text` can neither wrap nor scroll.
    /// `scrolls` (a table cell, whose table widens its columns and scrolls instead) stops at
    /// the readable floor, `ChatMath.minimumInlineFontSize`.
    static func inline(_ span: ChatMathSpan, size: CGFloat, weight: Font.Weight, maxWidth: CGFloat? = nil,
                       scrolls: Bool = false) -> Text {
        guard var drawn = rendered(span.source, display: span.display, size: size) else {
            return Text(verbatim: span.raw).font(Typography.app(size, weight))
        }
        if let maxWidth {
            var fitted = size
            // The width follows the size only roughly (side bearings, rounding): a second pass
            // closes what the first left over.
            let floor = scrolls ? CGFloat(ChatMath.minimumInlineFontSize(Double(size))) : 0
            for _ in 0..<2 where drawn.width > maxWidth && fitted > floor {
                fitted = CGFloat(ChatMath.inlineFontSize(Double(fitted), width: Double(drawn.width),
                                                         maxWidth: Double(maxWidth), minimum: Double(floor)))
                guard let smaller = rendered(span.source, display: span.display, size: fitted) else { break }
                drawn = smaller
            }
        }
        return Text(drawn.image).baselineOffset(-drawn.baseline)
    }

    /// Whether `span` is wider than `maxWidth` at `size` (so `inline` draws it smaller).
    static func overflows(_ span: ChatMathSpan, size: CGFloat, maxWidth: CGFloat) -> Bool {
        (rendered(span.source, display: span.display, size: size)?.width ?? 0) > maxWidth
    }
}

/// Inline markdown parsed with each formula as one `ChatMath.placeholder`, cut back apart:
/// the parsed runs between formulas, and the formulas in order.
enum ChatMathText {
    enum Piece {
        case text(AttributedSubstring)
        case math(ChatMathSpan)
    }

    /// nil when the placeholders and formulas do not pair up (the markdown dropped one, as in
    /// a link destination): the caller falls back to the text without formulas.
    static func pieces(_ parsed: AttributedString, spans: [ChatMathSpan]) -> [Piece]? {
        var pieces: [Piece] = []
        var remaining = spans[...]
        var start = parsed.startIndex
        let characters = parsed.characters
        var index = characters.startIndex
        while index < characters.endIndex {
            if characters[index] == ChatMath.placeholder {
                if start < index { pieces.append(.text(parsed[start..<index])) }
                guard let span = remaining.popFirst() else { return nil }
                pieces.append(.math(span))
                start = characters.index(after: index)
            }
            index = characters.index(after: index)
        }
        guard remaining.isEmpty else { return nil }
        if start < parsed.endIndex { pieces.append(.text(parsed[start..<parsed.endIndex])) }
        return pieces
    }
}

/// A display formula (`ChatMarkdownBlock.math`): its own block, at the column's leading edge
/// like every other block, in the reply's ink at the body size. Wider than the column, it
/// scrolls sideways instead of being cut or widening the transcript. If SwiftMath cannot
/// parse it, its source in the body font, unchanged.
///
/// VoiceOver and the UI tests read it as one image labelled with its LaTeX: `chat-math` when
/// typeset, `chat-math-source` when it shows its source, so a test can tell the two apart.
struct ChatMathBlock: View {
    let source: String
    var tone: ChatMarkdownTone = .reply

    @Environment(\.chatTextScale) private var chatTextScale
    @State private var viewportWidth: CGFloat = 0

    var body: some View {
        let size = 16 * chatTextScale * tone.scale
        let rendered = ChatMathRenderer.rendered(source, display: true, size: size)
        ScrollView(.horizontal) {
            Group {
                if let rendered {
                    rendered.image
                } else {
                    Text(verbatim: source)
                        .font(Typography.app(size))
                        .fixedSize()
                }
            }
            .foregroundStyle(tone.ink)
            .padding(.vertical, 2)
            .frame(minWidth: viewportWidth, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Exactly the column's width whatever the formula's (see `ChatMermaidView`).
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(Text(verbatim: source))
        .accessibilityIdentifier(rendered == nil ? "chat-math-source" : "chat-math")
    }
}

extension View {
    /// `chat-math-inline` on a text whose formulas are all typeset (`ChatInline.typesetsMath`),
    /// for the UI tests: the accessibility label reads each formula's LaTeX either way, so only
    /// this tells a drawn formula from its source. Other texts keep no identifier, as before.
    @ViewBuilder
    func chatMathIdentifier(_ typeset: Bool) -> some View {
        if typeset {
            accessibilityIdentifier("chat-math-inline")
        } else {
            self
        }
    }
}
