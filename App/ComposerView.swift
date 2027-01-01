import Combine
import HerdrKit
import ImageIO
import SwiftUI
import UIKit

/// A composer's text, held outside the state of the page the composer sits on. Read as the page
/// draws only inside a `ComposerDraftScope`: a keystroke then redraws the composer, not the page
/// with its list of messages. The rows' `.equatable()` alone does not hold: SwiftUI sometimes
/// redraws every row without asking it (#1496).
@Observable @MainActor
final class ComposerDraftText {
    var text: String

    init(_ text: String = "") { self.text = text }
}

/// Draws its content in a body of its own, so what the content reads from an `@Observable`
/// redraws this view and not the page that holds it.
struct ComposerDraftScope<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

extension View {
    /// For the UI tests: called in the body of a page that holds a composer, counts how often
    /// that body runs, so a test can tell that typing redraws the composer alone
    /// (`typeRedrawingOnlyTheComposer`).
    func countsPageRenders() -> some View {
        #if DEBUG
        let mocked = ScreenshotMock.mode != nil
        if mocked { ComposerPageRenders.count += 1 }
        return background { if mocked { ComposerPageRenderProbe() } }
        #else
        return self
        #endif
    }
}

#if DEBUG
@MainActor
private enum ComposerPageRenders {
    static var count = 0
}

/// `composer-page-renders`: the count as its label, polled. Its own view and state, so the
/// polling redraws nothing it counts.
private struct ComposerPageRenderProbe: View {
    @State private var count = 0

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityIdentifier("composer-page-renders")
            .accessibilityLabel("\(count)")
            .task {
                while !Task.isCancelled {
                    if ComposerPageRenders.count != count { count = ComposerPageRenders.count }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
    }
}
#endif

/// Geometry shared by the Terminal and Gram composers, from the approved HTML.
enum ComposerStyle {
    static let fontSize: CGFloat = 16
    static var lineHeight: CGFloat { 24 * Typography.scale }
    /// How far the typed text and its placeholder start in from the composer's own
    /// content padding. The round surface reads tighter than a rectangular one at the
    /// same padding, so the text needs a little more room on the left than the HTML's
    /// box gives it.
    ///
    /// LEADING PADDING ON THE FIELD, not the text container's inset. As a
    /// `textContainerInset` the glyphs moved inside an unchanged element frame, so a
    /// coordinate tap resolved to a different character: the existing iPad receipt for
    /// typing after a multiline paste failed deterministically (run 35340997265).
    /// Padding moves the element and its text together, so taps still land where they
    /// look like they land.
    static let textLeadingInset: CGFloat = 5
    static let actionHover = Color(red: 38 * 1.15 / 255, green: 42 * 1.15 / 255, blue: 69 * 1.15 / 255)
    static let primaryKeyHover = Color(red: 238 * 0.9 / 255, green: 240 * 0.9 / 255, blue: 247 * 0.9 / 255)
    /// One composer shape for the agent and Gram composers (desktop `.composer`).
    static let cornerRadius: CGFloat = 24
    /// Lines the field shows before its text scrolls. The pull-to-expand editor is the
    /// way to see more at once.
    static let visibleLines = 5
    /// The drag handle appears once the text reaches this many lines.
    static let handleLines = 3
    /// The round action buttons (mic, send, keyboard).
    static let actionSize: CGFloat = 44
    /// The card's padding around its row at rest.
    static let surfacePadding: CGFloat = 6
    /// The card's height at rest: one row of text beside the buttons. Hosts reserve
    /// exactly this much layout height; everything taller draws upward over the content
    /// above it, so typing never resizes that content.
    static var restingHeight: CGFloat { max(lineHeight, actionSize) + 2 * surfacePadding }
}

extension View {
    /// The composer's card (desktop `.composer`), shared by the agent composer and the guest
    /// Gram composer: a `surface` fill at `ComposerStyle.cornerRadius` with a hairline edge; focused, a
    /// `brand` edge with a 1 pt `brand` ring outside it.
    func composerChrome(focused: Bool) -> some View {
        composerSurface(focused: focused).composerFocusRing(focused: focused)
    }

    /// The card itself: the fill and its edge, inside the card's frame.
    func composerSurface(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: ComposerStyle.cornerRadius, style: .continuous)
        return background(Palette.surface, in: shape)
            .overlay {
                shape.strokeBorder(focused ? Palette.brand : Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                    .allowsHitTesting(false)
            }
    }

    /// The focused card's 1 pt `brand` ring, drawn outside the card's frame.
    func composerFocusRing(focused: Bool) -> some View {
        overlay {
            if focused {
                RoundedRectangle(cornerRadius: ComposerStyle.cornerRadius, style: .continuous)
                    .inset(by: -DesignTokens.Size.hairline)
                    .strokeBorder(Palette.brand, lineWidth: DesignTokens.Size.hairline)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// The attributes the composer text view renders with, shared with the layout so the
/// line count that decides one row versus toolbar is measured exactly as it is drawn.
enum ComposerTextMetrics {
    static func attributes() -> [NSAttributedString.Key: Any] {
        let size = ComposerStyle.fontSize * Typography.scale
        let lineHeight = ComposerStyle.lineHeight
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        let face = UIFont(name: "Geist-Regular", size: size) ?? .systemFont(ofSize: size)
        // A fixed line taller than the font puts the spare height ABOVE the glyphs, so a
        // single line sat low against the buttons it now shares a row with. The baseline
        // lands at lineHeight + descender; lift it so the cap height is centred.
        let lift = max(0, lineHeight / 2 + face.descender - face.capHeight / 2)
        return [.font: face, .foregroundColor: UIColor(Palette.text), .paragraphStyle: paragraph,
                .baselineOffset: lift]
    }

    private struct Key: Hashable {
        let text: String
        let width: CGFloat
        let fontSize: CGFloat
        let lineHeight: CGFloat
    }

    /// One redraw of a composer asks for the same few heights about ten times, and every chat
    /// change redraws it, so a long draft must not be typeset again for each.
    @MainActor private static var measuredHeights: [Key: CGFloat] = [:]
    @MainActor private(set) static var measurements = 0

    /// The height `text` needs at `width` in the composer's own type, snapped to whole lines.
    @MainActor static func height(of text: String, width: CGFloat) -> CGFloat {
        let key = Key(text: text, width: width, fontSize: ComposerStyle.fontSize * Typography.scale,
                      lineHeight: ComposerStyle.lineHeight)
        if let known = measuredHeights[key] { return known }
        let height = measure(text, width: width, attributes: attributes(), lineHeight: key.lineHeight)
        measurements += 1
        if measuredHeights.count >= 32 { measuredHeights.removeAll(keepingCapacity: true) }
        measuredHeights[key] = height
        return height
    }

    /// Measured from the string rather than from a laid-out text view.
    private static func measure(_ text: String, width: CGFloat,
                                attributes: [NSAttributedString.Key: Any], lineHeight: CGFloat) -> CGFloat {
        // boundingRect drops a trailing newline, which would hide the empty line a
        // pasted "a\n" ends on; the space gives that line something to measure.
        var measured = text
        if measured.isEmpty || measured.hasSuffix("\n") { measured += " " }
        let box = (measured as NSString).boundingRect(
            with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attributes,
            context: nil)
        return max(1, ceil(box.height / lineHeight)) * lineHeight
    }

    @MainActor static func lines(of text: String, width: CGFloat) -> Int {
        Int((height(of: text, width: width) / ComposerStyle.lineHeight).rounded())
    }
}

/// What each child of `AdaptiveComposerLayout` is, so optional children (the attachment
/// strip, the recording strip, the keyboard button) can come and go without the others
/// being misplaced.
enum ComposerRole { case start, field, recording, accessory, leading, actions }

private struct ComposerRoleKey: LayoutValueKey {
    static let defaultValue = ComposerRole.field
}

extension View {
    fileprivate func composerRole(_ role: ComposerRole) -> some View {
        layoutValue(key: ComposerRoleKey.self, value: role)
    }
}

/// One row at rest — the "/" button where there is one, text, then the leading tool and the
/// actions on the right — and, once `expanded`, the text at full width with the attachment strip and a toolbar
/// (leading tool left, actions right) underneath.
///
/// A single Layout rather than two view trees: switching trees would rebuild the text
/// view and drop its keyboard in the middle of typing. Here the same subviews only move,
/// and the move animates with whatever transaction changed `expanded`.
struct AdaptiveComposerLayout: Layout {
    var expanded: Bool
    /// Recording with nothing typed yet: the waveform takes the text row's place.
    var recordingReplacesField: Bool

    static let rowGap: CGFloat = 4
    static let recordingGap: CGFloat = 8
    static let toolbarGap: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        return CGSize(width: width, height: arrange(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                       cache: inout ()) {
        for (index, frame) in arrange(width: bounds.width, subviews: subviews).frames {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                                  proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (height: CGFloat, frames: [(Int, CGRect)]) {
        func index(_ role: ComposerRole) -> Int? {
            subviews.indices.first { subviews[$0][ComposerRoleKey.self] == role }
        }
        func size(_ index: Int?, width: CGFloat? = nil) -> CGSize {
            guard let index else { return .zero }
            return subviews[index].sizeThatFits(ProposedViewSize(width: width, height: nil))
        }
        let field = index(.field), recording = index(.recording), accessory = index(.accessory)
        let leading = index(.leading), actions = index(.actions), start = index(.start)
        let actionsSize = size(actions)
        let startSize = size(start)
        let leadingSize = size(leading)
        var frames: [(Int, CGRect)] = []

        func columnHeight(_ columnWidth: CGFloat) -> CGFloat {
            let fieldHeight = size(field, width: columnWidth).height
            guard recording != nil else { return fieldHeight }
            let recordingHeight = size(recording, width: columnWidth).height
            return recordingReplacesField ? max(fieldHeight, recordingHeight)
                : fieldHeight + Self.recordingGap + recordingHeight
        }

        /// The text and the recording strip stacked in a column `columnWidth` wide.
        func column(originX: CGFloat = 0, originY: CGFloat, width columnWidth: CGFloat) -> CGFloat {
            let fieldSize = size(field, width: columnWidth)
            let recordingSize = size(recording, width: columnWidth)
            if let field {
                frames.append((field, CGRect(x: originX, y: originY, width: columnWidth, height: fieldSize.height)))
            }
            guard let recording else { return fieldSize.height }
            if recordingReplacesField {
                let height = max(fieldSize.height, recordingSize.height)
                frames.append((recording, CGRect(x: originX, y: originY + (height - recordingSize.height) / 2,
                                                 width: columnWidth, height: recordingSize.height)))
                return height
            }
            let y = originY + fieldSize.height + Self.recordingGap
            frames.append((recording, CGRect(x: originX, y: y, width: columnWidth, height: recordingSize.height)))
            return fieldSize.height + Self.recordingGap + recordingSize.height
        }

        if !expanded {
            let trailing = actionsSize.width + (leading == nil ? 0 : leadingSize.width + Self.rowGap)
            let columnWidth = max(0, width - startSize.width - trailing - Self.rowGap)
            // A single line sits centred against the buttons.
            let stackHeight = columnHeight(columnWidth)
            let rowHeight = max(stackHeight, actionsSize.height, leadingSize.height)
            _ = column(originX: startSize.width, originY: (rowHeight - stackHeight) / 2, width: columnWidth)
            if let start {
                frames.append((start, CGRect(origin: CGPoint(x: 0, y: rowHeight - startSize.height), size: startSize)))
            }
            if let actions {
                frames.append((actions, CGRect(x: width - actionsSize.width, y: rowHeight - actionsSize.height,
                                               width: actionsSize.width, height: actionsSize.height)))
            }
            if let leading {
                frames.append((leading, CGRect(x: width - actionsSize.width - Self.rowGap - leadingSize.width,
                                               y: rowHeight - leadingSize.height,
                                               width: leadingSize.width, height: leadingSize.height)))
            }
            // Staged attachments always expand the composer; this only keeps a stray
            // accessory visible if a caller ever shows one in the single row.
            if let accessory {
                let accessorySize = size(accessory, width: width)
                frames = frames.map { ($0.0, $0.1.offsetBy(dx: 0, dy: accessorySize.height + Self.toolbarGap)) }
                frames.append((accessory, CGRect(origin: .zero, size: CGSize(width: width, height: accessorySize.height))))
                return (rowHeight + accessorySize.height + Self.toolbarGap, frames)
            }
            return (rowHeight, frames)
        }

        var y = column(originY: 0, width: width) + Self.toolbarGap
        if let accessory {
            let accessorySize = size(accessory, width: width)
            frames.append((accessory, CGRect(x: 0, y: y, width: width, height: accessorySize.height)))
            y += accessorySize.height + Self.toolbarGap
        }
        let rowHeight = max(actionsSize.height, leadingSize.height)
        if let start {
            frames.append((start, CGRect(origin: CGPoint(x: 0, y: y + (rowHeight - startSize.height) / 2),
                                         size: startSize)))
        }
        if let leading {
            frames.append((leading, CGRect(x: startSize.width, y: y + (rowHeight - leadingSize.height) / 2,
                                           width: leadingSize.width, height: leadingSize.height)))
        }
        if let actions {
            frames.append((actions, CGRect(x: width - actionsSize.width, y: y + (rowHeight - actionsSize.height) / 2,
                                           width: actionsSize.width, height: actionsSize.height)))
        }
        return (y + rowHeight, frames)
    }
}

private struct ComposerEditorRoomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// How far the composer may grow above its resting row: the height of the host
    /// content it grows over (the terminal) or into (Gram's message list, plus whatever
    /// the composer has already taken from it). It MUST NOT change when the composer's
    /// own height changes, or the drag handle can hide the room that made it appear.
    /// Zero hides the handle.
    var composerEditorRoom: CGFloat {
        get { self[ComposerEditorRoomKey.self] }
        set { self[ComposerEditorRoomKey.self] = newValue }
    }
}

/// The Terminal and Gram composer: one row at rest, a toolbar under the text once it
/// wraps, a drag handle that opens a tall editor for long prompts, and the recording
/// waveform and glowing border while dictating.
///
/// `field` receives the height the editor wants (nil when closed) and must pass it to
/// `ComposerTextField(fixedHeight:)`. `actions` hosts the mic and send buttons;
/// `leading` the keyboard button. Both are measured, not assumed.
struct AdaptiveComposer<Field: View, Accessory: View, Leading: View, Actions: View>: View {
    let text: String
    let isFocused: Bool
    var hasAccessory = false
    /// Whether `leading` is shown. Explicit rather than an empty builder, because a
    /// hidden view cannot report that its width went back to zero.
    var showsLeading = false
    var isRecording = false
    /// Opens the agent's "/" commands; nil shows no button for them. Hosts set it only while
    /// the text is empty, so it never takes width from typed text.
    var onCommands: (() -> Void)?
    @ViewBuilder var field: (CGFloat?) -> Field
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var actions: () -> Actions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var meter = VoiceLevelMeter()
    /// Tells this composer apart from those of the other mounted pages (`HangWatch.trace`).
    @Namespace private var instance
    @State private var contentWidth: CGFloat = 0
    @State private var actionsWidth: CGFloat = 0
    @State private var leadingWidth: CGFloat = 0
    @State private var wrapped = false
    /// Counts open/close changes of the editor, for the haptic.
    @State private var editorToggles = 0
    /// The editor's text height while it is open or being dragged; nil when closed.
    @State private var editorHeight: CGFloat?
    @State private var dragStartHeight: CGFloat?
    @State private var dragBeganOpen = false
    /// Space above the resting row that the composer may grow into, from the host. It
    /// must not depend on the composer's own height (see `composerEditorRoom`).
    @Environment(\.composerEditorRoom) private var liveRoom
    /// The card's measured height, for how much of that room it already uses.
    @State private var cardHeight: CGFloat = 0
    /// Room left above the card with the editor closed. Frozen while the editor is open
    /// or being dragged, because the editor itself uses it.
    @State private var available: CGFloat = 0

    /// The text starts where it always has: 6 points of surface padding plus this.
    private static var fieldLeading: CGFloat { ComposerStyle.textLeadingInset + 7 }
    private var lineHeight: CGFloat { ComposerStyle.lineHeight }
    private var editorOpen: Bool { editorHeight != nil }
    private static var fieldInsets: CGFloat { fieldLeading + 2 }
    private var trimmedEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private var inlineTextWidth: CGFloat {
        contentWidth - actionsWidth - (showsLeading ? leadingWidth + AdaptiveComposerLayout.rowGap : 0)
            - AdaptiveComposerLayout.rowGap - Self.fieldInsets
    }

    /// Whether the text needs more than the single row. Once wrapped it stays wrapped
    /// until the text fits with room to spare, so typing at the edge cannot flicker
    /// between the two arrangements.
    private var wrapsNow: Bool {
        guard contentWidth > 0 else { return false }
        let width = wrapped ? inlineTextWidth - 16 : inlineTextWidth
        return ComposerTextMetrics.lines(of: text, width: width) > 1
    }

    private var fullLines: Int {
        guard contentWidth > 0 else { return 1 }
        return ComposerTextMetrics.lines(of: text, width: contentWidth - Self.fieldInsets)
    }

    private var expanded: Bool { hasAccessory || editorOpen || wrapsNow }
    /// Content the editor always leaves visible above itself.
    private static var editorKeepsVisible: CGFloat { 48 }
    /// What the handle's own row adds to the card, so the room calculation can leave it
    /// out: counting it let the handle hide itself as soon as it appeared.
    private static var handleRowHeight: CGFloat { 9 }
    /// Extra height the editor may take beyond the inline field: the room left above the
    /// card, minus what must stay visible, in whole lines.
    private var editorExtra: CGFloat {
        floor(max(0, available - Self.editorKeepsVisible) / lineHeight) * lineHeight
    }
    /// The handle only appears when opening the editor would show at least one more line.
    private var showsHandle: Bool {
        !isRecording && (editorOpen || (fullLines >= ComposerStyle.handleLines && editorExtra >= lineHeight))
    }
    private var naturalFieldHeight: CGFloat { CGFloat(min(fullLines, ComposerStyle.visibleLines)) * lineHeight }
    /// The editor grows upward over the host's content, like the rest of the card.
    private var maxEditorHeight: CGFloat { naturalFieldHeight + editorExtra }

    private var growth: Animation? { reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86) }
    private var rearrange: Animation? { reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 0.8) }
    /// What `.animation(_:value:)` did for the card's resizes, except that a Chat send's clear
    /// shrinks it on the new bubble's spring (`ChatSendMotion.composerResize`).
    private func resize(_ transaction: inout Transaction, otherwise: Animation?) {
        guard !transaction.disablesAnimations else { return }
        transaction.animation = ChatSendMotion.composerResize(transaction, reduceMotion: reduceMotion,
                                                              otherwise: otherwise)
    }

    var body: some View {
        let _ = HangWatch.trace("composer", id: "\(instance.hashValue)", [
            "draft": text, "focus": isFocused, "accessory": hasAccessory, "leading": showsLeading,
            "recording": isRecording, "width": contentWidth, "actionsWidth": actionsWidth,
            "leadingWidth": leadingWidth, "wrapped": wrapped, "editor": editorHeight,
            "room": liveRoom, "card": cardHeight, "available": available])
        let preview = isRecording ? meter.liveDictation : nil
        let expanded = expanded || preview != nil
        // The send gate remains busy through permission and the whole upload. Only run
        // the waveform and glow animation clocks while a microphone is actually live.
        let listening = isRecording && meter.startedAt != nil
        let replacesField = (listening || preview != nil) && trimmedEmpty
        AdaptiveComposerLayout(expanded: expanded, recordingReplacesField: replacesField) {
            if let onCommands {
                Button(action: onCommands) {
                    ComposerActionIcon(image: Image("ComposerSlash"))
                }
                .buttonStyle(ComposerIconButtonStyle())
                .accessibilityLabel("Commands")
                .accessibilityIdentifier("chat-commands-button")
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
                .composerRole(.start)
            }
            field(editorHeight)
                .padding(.leading, Self.fieldLeading)
                .padding(.trailing, 2)
                .opacity(replacesField ? 0 : 1)
                .composerRole(.field)
            if let preview {
                LiveDictationStrip(dictator: preview)
                    .padding(.leading, Self.fieldLeading)
                    .transition(.opacity)
                    .composerRole(.recording)
            } else if listening {
                VoiceWaveformStrip()
                    .padding(.leading, Self.fieldLeading)
                    .transition(.opacity)
                    .composerRole(.recording)
            }
            accessory().composerRole(.accessory)
            if showsLeading {
                leading()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { leadingWidth = $0 }
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    .composerRole(.leading)
            }
            actions()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { actionsWidth = $0 }
                .composerRole(.actions)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        .padding(.top, expanded ? (showsHandle ? 11 + Self.handleRowHeight : 11) : ComposerStyle.surfacePadding)
        .padding(.bottom, ComposerStyle.surfacePadding)
        .padding(.leading, ComposerStyle.surfacePadding)
        .padding(.trailing, ComposerStyle.surfacePadding)
        .transaction(value: fullLines) { resize(&$0, otherwise: growth) }
        .transaction(value: expanded) { resize(&$0, otherwise: rearrange) }
        .animation(rearrange, value: isRecording)
        .animation(rearrange, value: showsLeading)
        .animation(rearrange, value: onCommands != nil)
        .transaction(value: showsHandle) { resize(&$0, otherwise: rearrange) }
        .onChange(of: wrapsNow) { _, now in wrapped = now }
        .composerSurface(focused: isFocused && !isRecording)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-card")
        .background(alignment: .top) { edgeProbe("composer-card-top") }
        // The ring after the identifier: it draws 1 pt outside the card, and the card's frame
        // (what layout and the UI tests measure) stays the card's own.
        .composerFocusRing(focused: isFocused && !isRecording)
        .overlay {
            if listening {
                VoiceGlowBorder(cornerRadius: ComposerStyle.cornerRadius)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if showsHandle {
                handle
                    .transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .top)))
            }
        }
        // The overlays sit outside the animated content above, so their transitions need
        // their own animation.
        .transaction(value: showsHandle) { resize(&$0, otherwise: rearrange) }
        .animation(rearrange, value: isRecording)
        .environment(meter)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
        .onChange(of: liveRoom, initial: true) { _, _ in refreshAvailable() }
        .onChange(of: cardHeight) { _, _ in refreshAvailable() }
        .onChange(of: editorOpen) { _, _ in refreshAvailable() }
        // Sending or clearing the text, or starting to dictate, closes the editor.
        .onChange(of: trimmedEmpty) { _, empty in if empty { setEditor(nil) } }
        .onChange(of: isRecording) { _, recording in if recording { setEditor(nil) } }
        .sensoryFeedback(.impact(weight: .light), trigger: editorToggles)
    }

    private var handle: some View {
        Capsule()
            .fill(Palette.textFaint)
            .frame(width: 36, height: 4)
            .frame(width: 72, height: 22)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        if dragStartHeight == nil {
                            dragStartHeight = editorHeight ?? naturalFieldHeight
                            dragBeganOpen = editorOpen
                        }
                        guard let start = dragStartHeight, abs(value.translation.height) > 3 else { return }
                        var direct = Transaction()
                        direct.disablesAnimations = true
                        withTransaction(direct) {
                            editorHeight = Self.rubberBand(start - value.translation.height,
                                                           lower: naturalFieldHeight, upper: maxEditorHeight)
                        }
                    }
                    .onEnded { value in
                        let start = dragStartHeight ?? naturalFieldHeight
                        dragStartHeight = nil
                        let target: CGFloat?
                        if abs(value.translation.height) <= 3 {
                            target = dragBeganOpen ? nil : maxEditorHeight
                        } else {
                            let predicted = start - value.predictedEndTranslation.height
                            target = predicted > (naturalFieldHeight + maxEditorHeight) / 2 ? maxEditorHeight : nil
                        }
                        if (target != nil) != dragBeganOpen { editorToggles += 1 }
                        animateEditor(to: target)
                    })
            .accessibilityElement()
            .accessibilityLabel(editorOpen ? "Collapse editor" : "Expand editor")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { setEditor(editorOpen ? nil : maxEditorHeight) }
            .accessibilityIdentifier("composer-expand-handle")
    }

    /// Room above the card = host room minus the card's growth past its resting row.
    /// The handle row is left out of that growth, so showing the handle cannot take away
    /// the room that made it appear.
    private func refreshAvailable() {
        guard !editorOpen, dragStartHeight == nil else { return }
        let handleRow = showsHandle ? Self.handleRowHeight : 0
        let grown = max(0, cardHeight - ComposerStyle.restingHeight - handleRow)
        available = max(0, liveRoom - grown)
    }

    private func setEditor(_ height: CGFloat?) {
        guard editorHeight != height else { return }
        if (height != nil) != editorOpen { editorToggles += 1 }
        animateEditor(to: height)
    }

    private func animateEditor(to height: CGFloat?) {
        let animation: Animation? = reduceMotion
            ? .easeInOut(duration: 0.15)
            : .interactiveSpring(response: 0.45, dampingFraction: 0.8)
        withAnimation(animation) { editorHeight = height }
    }

    /// Follows the finger inside [lower, upper] and resists beyond it.
    private static func rubberBand(_ value: CGFloat, lower: CGFloat, upper: CGFloat) -> CGFloat {
        if value > upper { return upper + (value - upper) * 0.25 }
        if value < lower { return lower - (lower - value) * 0.25 }
        return value
    }
}

struct ComposerActionIcon: View {
    let image: Image
    var tint: Color?
    var primary = false
    var busy = false
    /// While busy: the share of the files Send waits on that has uploaded (0...1), drawn
    /// as a ring in place of the spinner. Nil spins.
    var progress: Double?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        ZStack {
            Circle().fill(hovering && isEnabled
                          ? (primary ? .white : ComposerStyle.actionHover)
                          : (primary ? Palette.text : Palette.surfaceRaised))
                .frame(width: 40, height: 40)
            if busy, let progress {
                ZStack {
                    Circle().stroke(lineWidth: 2).opacity(0.3)
                    Circle().trim(from: 0, to: progress)
                        .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 18, height: 18)
                .transition(AppMotion.opacityTransition)
            } else if busy {
                ComposerSendingIcon()
                    .transition(AppMotion.opacityTransition)
            } else {
                image.resizable().renderingMode(.template).scaledToFit()
                    .frame(width: 18, height: 18)
                    .transition(AppMotion.opacityTransition)
            }
        }
        .foregroundStyle(tint ?? (primary ? Palette.ground : Palette.textDim))
        .frame(width: ComposerStyle.actionSize, height: ComposerStyle.actionSize)
        .contentShape(Circle())
        .opacity(isEnabled ? 1 : 0.45)
        .animation(AppMotion.press(reduceMotion: reduceMotion), value: hovering)
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: busy)
        .onHover { hovering = $0 }
    }
}

/// Tactile press feedback for round composer action icons (`ComposerActionIcon`):
/// scales gently to 0.93 while held, respecting Reduce Motion and `UITestMotion.off`.
struct ComposerIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(ComposerIconPressLook(pressed: configuration.isPressed))
    }
}

private struct ComposerIconPressLook: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion && AppMotion.allowed ? 0.93 : 1)
            .opacity(pressed ? 0.86 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}

/// Press feedback for terminal quick-key caps (`ComposerQuickKeyLabel`): the cap fills while
/// held, as it does under the pointer (a grouped cap is otherwise clear, so a scale alone barely
/// showed), and scales gently to 0.95, respecting Reduce Motion and `UITestMotion.off`.
struct ComposerQuickKeyButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.composerQuickKeyPressed, configuration.isPressed)
            .modifier(ComposerQuickKeyPressLook(pressed: configuration.isPressed))
    }
}

private struct ComposerQuickKeyPressedKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Whether the quick-key cap's button is held (`ComposerQuickKeyButtonStyle`).
    var composerQuickKeyPressed: Bool {
        get { self[ComposerQuickKeyPressedKey.self] }
        set { self[ComposerQuickKeyPressedKey.self] = newValue }
    }
}

private struct ComposerQuickKeyPressLook: ViewModifier {
    let pressed: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed && !reduceMotion && AppMotion.allowed ? 0.95 : 1)
            .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
    }
}

struct ComposerQuickKeyLabel: View {
    let text: String
    var imageName: String?
    var primary = false
    var armed = false
    /// Drawn inside a `ComposerKeyGroup`: the group owns the surface and the capsule's ends,
    /// so the cap only fills while armed or hovered.
    var grouped = false
    var minWidth: CGFloat = 44
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.composerQuickKeyPressed) private var pressed
    @State private var hovering = false

    /// Held or under the pointer: the cap lights the way `surfaceRaised` marks a pressed state.
    private var lit: Bool { (hovering || pressed) && isEnabled }

    private var fill: Color {
        // Armed and held: a lighter brand, so the press shows without motion (Reduce Motion).
        if armed { return lit ? Palette.brand.opacity(0.75) : Palette.brand }
        if primary { return lit ? ComposerStyle.primaryKeyHover : Palette.text }
        if grouped { return lit ? Palette.surfaceRaised : .clear }
        return lit ? Palette.surfaceRaised : Palette.surface
    }

    var body: some View {
        HStack(spacing: 4) {
            if armed {
                Circle()
                    .fill(Palette.onAccent)
                    .frame(width: 5, height: 5)
                    .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                    .accessibilityHidden(true)
            }
            if let imageName {
                Image(imageName).resizable().renderingMode(.template).frame(width: 14, height: 14)
            } else {
                Text(text).font(.system(size: 12 * Typography.scale, design: .monospaced))
            }
        }
        .foregroundStyle(armed ? Palette.onAccent : (primary ? Palette.ground : Palette.textDim))
        .padding(.horizontal, 10)
        .frame(minWidth: minWidth, minHeight: 34)
        // All capsules (owner, 2026-11-24): a lone key, the pinned Return included, is a capsule;
        // a grouped key fills square and the group's capsule clips it.
        .background {
            if grouped { Rectangle().fill(fill) } else { Capsule().fill(fill) }
        }
        .opacity(isEnabled ? 1 : 0.4)
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: armed)
        .animation(AppMotion.press(reduceMotion: reduceMotion), value: hovering)
        .animation(AppMotion.press(reduceMotion: reduceMotion), value: pressed)
        .onHover { hovering = $0 }
    }
}

/// Related key caps sharing one `surface` capsule (#359; all capsules, owner 2026-11-24): square
/// joins inside, the capsule's round ends outside. Place a `ComposerKeyDivider` between caps.
struct ComposerKeyGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .background(Palette.surface)
            .clipShape(Capsule())
    }
}

/// The hairline between two caps of a `ComposerKeyGroup`.
struct ComposerKeyDivider: View {
    var body: some View {
        Rectangle().fill(Palette.hairline).frame(width: 1, height: 18)
            .accessibilityHidden(true)
    }
}

/// Clock-driven rather than a repeatForever `.animation(_, value:)`: that also caught any
/// layout move in the same transaction as its onAppear (the composer rearranges as a send
/// starts), so the icon swung between positions forever.
private struct ComposerSendingIcon: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(paused: reduceMotion || !AppMotion.allowed)) { timeline in
            Image("ComposerSending").resizable().renderingMode(.template)
                .frame(width: 18, height: 18)
                .rotationEffect(reduceMotion || !AppMotion.allowed ? .zero : ClockSpin.angle(at: timeline.date, period: 1.2))
        }
        .frame(width: 18, height: 18)
    }
}

/// A steady rotation read from the clock, for spinners that must never animate anything
/// else.
enum ClockSpin {
    static func angle(at date: Date, period: TimeInterval, from start: Double = 0) -> Angle {
        let turns = date.timeIntervalSinceReferenceDate / period
        return .degrees(start + 360 * (turns - turns.rounded(.down)))
    }
}

enum ComposerAttachmentState: Equatable {
    case ready
    case waiting
    case uploading(sent: Int, total: Int)
    /// Its pre-upload landed: Send only has to post it.
    case uploaded
    /// Its pre-upload failed: tap the chip to upload it again (Send also retries it).
    case uploadFailed
    case sending
    case sent
    case failed

    /// One staged file's chip, the same rule in every composer. The composer's uploader
    /// (`ComposerUploader`) takes a file from waiting, to its upload ring, to uploaded as
    /// soon as it is added; while a send runs, the file being posted shows so. The file a
    /// send stopped on is `failed` until the next send, and a posted one is `sent`.
    static func `for`(
        _ attachment: ComposerAttachment, upload: ComposerUploader.Phase?, sending: Bool,
        sendingID: UUID?, failedID: UUID?
    ) -> ComposerAttachmentState {
        if attachment.id == failedID { return .failed }
        if attachment.messageID != nil { return .sent }
        switch upload {
        case .uploading(let sent, let total):
            return .uploading(sent: sent, total: total)
        case .queued, .paused:
            return .waiting
        case .failed:
            return .uploadFailed
        case .uploaded:
            return sending && attachment.id == sendingID ? .sending : .uploaded
        case nil:
            guard sending else { return .ready }
            return attachment.id == sendingID ? .sending : .waiting
        }
    }

    var progress: Double? {
        guard case let .uploading(sent, total) = self, total > 0 else { return nil }
        return min(1, max(0, Double(sent) / Double(total)))
    }

    var isFailed: Bool {
        self == .failed || self == .uploadFailed
    }

    var isSent: Bool {
        if case .sent = self { return true }
        return false
    }

    var isIndeterminate: Bool {
        switch self {
        case .sending: return true
        case .uploading(_, let total): return total <= 0
        default: return false
        }
    }

    func label(size: Int) -> String {
        let sizeLabel = GramFile.displaySize(of: UInt64(max(0, size)))
        switch self {
        case .ready, .uploaded: return "\(sizeLabel) · Ready"
        case .waiting: return "\(sizeLabel) · Waiting"
        case .uploading:
            guard let progress else { return "Uploading…" }
            return "\(Int((progress * 100).rounded()))% · \(sizeLabel)"
        case .uploadFailed: return "Upload failed · tap to retry"
        case .sending: return "Sending…"
        case .sent: return "Sent · \(sizeLabel)"
        case .failed: return "Failed · tap send to retry"
        }
    }

    /// The chip's accessibility value: where its upload stands.
    var accessibilityValue: String {
        switch self {
        case .ready: return "Not uploaded"
        case .waiting: return "Waiting to upload"
        case .uploading:
            guard let progress else { return "Uploading" }
            return "Uploading \(Int((progress * 100).rounded())) percent"
        case .uploaded: return "Uploaded"
        case .uploadFailed: return "Upload failed"
        case .sending: return "Sending"
        case .sent: return "Sent"
        case .failed: return "Failed"
        }
    }
}

struct ComposerAttachmentChip: View {
    let name: String
    let size: Int
    let isImage: Bool
    var previewURL: URL? = nil
    let state: ComposerAttachmentState
    let canRemove: Bool
    let onRemove: () -> Void
    /// Uploads the file again after its pre-upload failed (`ComposerAttachmentState.uploadFailed`).
    var onRetry: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringRemove = false
    @State private var thumbnail: UIImage?

    private static let tileSize: CGFloat = 56
    private static let badgeSize: CGFloat = 18
    private static let badgeOutset: CGFloat = 6
    private static let tileShape = RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)

    private var metaText: String {
        switch state {
        case .ready, .uploaded:
            return GramFile.displaySize(of: UInt64(max(0, size)))
        default:
            return state.label(size: size)
        }
    }

    var body: some View {
        Group {
            if isImage {
                imageTile
            } else {
                fileTile
            }
        }
        .overlay(alignment: .topTrailing) {
            removeBadge
                .offset(x: Self.badgeOutset, y: -Self.badgeOutset)
        }
        // Reserve room for the outer corner badge so ScrollView(.horizontal) never clips it.
        .padding(.top, Self.badgeOutset)
        .padding(.trailing, Self.badgeOutset)
        // A failed pre-upload retries from a tap anywhere on the tile except its remove badge.
        .contentShape(Rectangle())
        .onTapGesture { if state == .uploadFailed { onRetry() } }
        .accessibilityElement(children: .contain)
        .accessibilityValue(state.accessibilityValue)
        .accessibilityActions {
            if state == .uploadFailed { Button("Retry upload", action: onRetry) }
        }
        .task(id: previewURL) {
            guard isImage, let previewURL else {
                thumbnail = nil
                return
            }
            thumbnail = await Self.decodeThumbnail(from: previewURL)
        }
    }

    private var imageTile: some View {
        ZStack {
            Palette.groundMachine
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                Image("ComposerPhoto")
                    .resizable()
                    .renderingMode(.template)
                    .frame(width: 20, height: 20)
                    .foregroundStyle(Palette.textDim)
            }

            if state.progress != nil || state.isIndeterminate {
                Palette.scrim
                TransferRing(progress: state.progress)
                    .frame(width: 24, height: 24)
                    .transition(AppMotion.opacityTransition)
            } else if state.isFailed {
                Palette.scrim
                VStack(spacing: 3) {
                    Image("ComposerAlert")
                        .resizable()
                        .renderingMode(.template)
                        .frame(width: 16, height: 16)
                        .foregroundStyle(Palette.text)
                    StatusDot(.died)
                }
                .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: state)
        .frame(width: Self.tileSize, height: Self.tileSize)
        .clipShape(Self.tileShape)
        .overlay(Self.tileShape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        // One element named after the file, like the file tile's name text: VoiceOver reads
        // the attachment once, not each layer of the tile.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityAddTraits(.isImage)
    }

    private var fileTile: some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            ZStack {
                if state.progress != nil || state.isIndeterminate {
                    TransferRing(progress: state.progress)
                        .frame(width: 18, height: 18)
                        .transition(AppMotion.opacityTransition)
                } else {
                    Image(state.isFailed ? "ComposerAlert" : "ComposerFile")
                        .resizable()
                        .renderingMode(.template)
                        .frame(width: 16, height: 16)
                        .foregroundStyle(state.isFailed ? Palette.text : Palette.textDim)
                }
            }
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: state)
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(name)
                    .font(Typography.app(12.5, .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    if state.isFailed { StatusDot(.died) }
                    Text(metaText)
                        .font(Typography.machine(11))
                        .foregroundStyle(state.isFailed ? Palette.text : Palette.textFaint)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
            .frame(minWidth: 0, alignment: .leading)
        }
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .frame(height: Self.tileSize)
        .frame(minWidth: 112, maxWidth: 170, alignment: .leading)
        .background(Palette.surfaceRaised, in: Self.tileShape)
        .overlay(Self.tileShape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
    }

    private var removeBadge: some View {
        Button(action: onRemove) {
            Image(systemName: "xmark")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(hoveringRemove && canRemove ? Palette.ground : Palette.textDim)
                .frame(width: Self.badgeSize, height: Self.badgeSize)
                .background(hoveringRemove && canRemove ? Palette.text : Palette.surfaceRaised, in: Circle())
                .overlay(Circle().strokeBorder(Palette.surface, lineWidth: 1.5))
                .contentShape(.interaction, TouchTarget(dx: 10, dy: 10))
        }
        .buttonStyle(.plain)
        .disabled(!canRemove)
        .opacity(canRemove ? 1 : 0.25)
        .onHover { hoveringRemove = $0 }
        .accessibilityLabel("Remove \(name)")
    }

    private static func decodeThumbnail(from url: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return UIImage(contentsOfFile: url.path)
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 168,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return UIImage(contentsOfFile: url.path)
        }.value
    }
}

/// The composer's upload ring, also Gram's download ring: a hairline track with the
/// progress arc from 12 o'clock, or a clock-spun arc while the total is unknown.
struct TransferRing: View {
    /// 0...1, or nil for the indeterminate spin.
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(Palette.hairline, lineWidth: 2)
            if let progress {
                Circle().trim(from: 0, to: progress)
                    .stroke(Palette.text, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(reduceMotion || !AppMotion.allowed ? nil : .linear(duration: 0.2), value: progress)
            } else {
                TimelineView(.animation(paused: reduceMotion || !AppMotion.allowed)) { timeline in
                    Circle().trim(from: 0, to: 0.23)
                        .stroke(Palette.text, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(reduceMotion || !AppMotion.allowed ? .degrees(-90)
                                        : ClockSpin.angle(at: timeline.date, period: 1.3, from: -90))
                }
            }
        }
    }
}

/// Whether a software keyboard is covering the screen, so the composer should offer a
/// button to dismiss it. Focus alone does not prove that (notably on iPad).
///
/// Judged from the keyboard's on-screen height, not from `GCKeyboard`. With a hardware
/// keyboard attached iOS shows only a short shortcut bar, and that stays hidden here. But
/// `GCKeyboard.coalesced` can report a keyboard while the full software keyboard is still
/// up (the simulator does; so can a phone with a paired keyboard), which used to hide the
/// only way to dismiss it.
@MainActor
final class ComposerKeyboard: ObservableObject {
    @Published private(set) var isVisible = false
    private var keyboardFrame = CGRect.zero
    /// The screen the keyboard is on (the notification's object). Not UIScreen.main:
    /// iPhone Duo has two displays, and the keyboard is on whichever is in use.
    private var keyboardScreen = CGRect.zero
    private var observations: Set<AnyCancellable> = []
    /// Whether the owner's composer is on screen. A hidden owner (a pane kept warm behind the
    /// list, an inactive tab) still records each keyboard frame but publishes nothing: one
    /// publication redraws the whole owner, and every warm pane redrawing for the agent search's
    /// keyboard hung the main thread long enough for the watchdog (0x8BADF00D) on iPhone.
    /// Turning it back on publishes the current state once.
    var tracking = true {
        didSet { if tracking != oldValue, tracking { updateVisibility() } }
    }

    init() {
        let center = NotificationCenter.default
        center.publisher(for: UIResponder.keyboardWillChangeFrameNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] note in
                guard let self else { return }
                keyboardFrame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
                keyboardScreen = (note.object as? UIScreen)?.bounds ?? .zero
                updateVisibility()
            }.store(in: &observations)
        center.publisher(for: UIResponder.keyboardWillHideNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.keyboardFrame = .zero
                self?.updateVisibility()
            }.store(in: &observations)
    }

    /// Taller than any shortcut or candidate bar shown with a hardware keyboard, shorter
    /// than any software keyboard, including the iPad's floating one.
    static let softwareKeyboardMinimumHeight: CGFloat = 150

    private func updateVisibility() {
        guard tracking else { return }
        let covered = keyboardFrame.intersection(keyboardScreen).height
        // Every mounted composer receives each frame of an interactive dismissal.
        // Publishing the same value still invalidates the pane that owns this object.
        let visible = !ProcessInfo.processInfo.isiOSAppOnMac && covered >= Self.softwareKeyboardMinimumHeight
        if visible != isVisible { isVisible = visible }
    }
}
