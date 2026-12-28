import HerdrKit
import SwiftUI
import UIKit

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias Radius = DesignTokens.Radius
private typealias TypeStyle = DesignTokens.Text

/// Touch & Apple Pencil capture overlay for Step 4 Comment Mode (`herdrup#1555`, `SPEC-step3-4` §9.8).
///
/// Supports:
/// - Finger tap and Apple Pencil tap (creates a focused target ring around the tap point).
/// - Finger drag and Apple Pencil drag (selects an explicit rectangle on pages, PDFs, or images).
/// - All coordinates originate strictly from OUR native overlay (never from untrusted page data).
struct CommentTouchCaptureView: UIViewRepresentable {
    let onRegionSelected: (_ rect: CGRect, _ tapPoint: CGPoint, _ isDrag: Bool, _ isPencil: Bool) -> Void

    func makeUIView(context: Context) -> CaptureUIView {
        let view = CaptureUIView()
        view.backgroundColor = .clear
        view.onRegionSelected = onRegionSelected
        return view
    }

    func updateUIView(_ uiView: CaptureUIView, context: Context) {
        uiView.onRegionSelected = onRegionSelected
    }

    final class CaptureUIView: UIView {
        var onRegionSelected: ((_ rect: CGRect, _ tapPoint: CGPoint, _ isDrag: Bool, _ isPencil: Bool) -> Void)?
        private var startPoint: CGPoint?
        private var currentRect: CGRect?
        private var usedPencil = false

        private let selectionLayer: CAShapeLayer = {
            let layer = CAShapeLayer()
            layer.fillColor = UIColor(Palette.brand).withAlphaComponent(0.14).cgColor
            layer.strokeColor = UIColor(Palette.brand).cgColor
            layer.lineWidth = DesignTokens.Size.focusRing
            layer.lineCap = .round
            layer.lineJoin = .round
            return layer
        }()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = false
            layer.addSublayer(selectionLayer)
        }

        required init?(coder: NSCoder) { nil }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first else { return }
            let pt = touch.location(in: self)
            startPoint = pt
            usedPencil = (touch.type == .pencil)
            currentRect = CGRect(x: pt.x - 24, y: pt.y - 24, width: 48, height: 48)
            updateSelectionPath(currentRect)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first, let start = startPoint else { return }
            let pt = touch.location(in: self)
            let dx = abs(pt.x - start.x)
            let dy = abs(pt.y - start.y)
            if dx > 10 || dy > 10 {
                currentRect = CGRect(
                    x: min(start.x, pt.x),
                    y: min(start.y, pt.y),
                    width: max(24, dx),
                    height: max(24, dy)
                )
            } else {
                currentRect = CGRect(x: pt.x - 24, y: pt.y - 24, width: 48, height: 48)
            }
            updateSelectionPath(currentRect)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let touch = touches.first, let start = startPoint else { return }
            let end = touch.location(in: self)
            let dx = abs(end.x - start.x)
            let dy = abs(end.y - start.y)
            let finalRect: CGRect
            let tapPoint: CGPoint
            let isDrag = dx > 12 || dy > 12
            if isDrag {
                finalRect = CGRect(
                    x: min(start.x, end.x),
                    y: min(start.y, end.y),
                    width: max(36, dx),
                    height: max(36, dy)
                ).intersection(bounds)
                tapPoint = CGPoint(x: finalRect.midX, y: finalRect.midY)
            } else {
                // Single tap (finger or Apple Pencil): fallback box around our tap if element rect is unavailable.
                let halfW: CGFloat = 96
                let halfH: CGFloat = 48
                finalRect = CGRect(
                    x: end.x - halfW,
                    y: end.y - halfH,
                    width: halfW * 2,
                    height: halfH * 2
                ).intersection(bounds)
                tapPoint = end
            }
            startPoint = nil
            currentRect = nil
            updateSelectionPath(nil)
            if !finalRect.isNull, finalRect.width >= 8, finalRect.height >= 8 {
                onRegionSelected?(finalRect, tapPoint, isDrag, usedPencil)
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            startPoint = nil
            currentRect = nil
            updateSelectionPath(nil)
        }

        private func updateSelectionPath(_ rect: CGRect?) {
            guard let rect else {
                selectionLayer.path = nil
                return
            }
            selectionLayer.path = UIBezierPath(roundedRect: rect, cornerRadius: DesignTokens.Radius.tile).cgPath
        }
    }
}

/// Pending comment selection shown in the floating popover (`v2-W.png`).
struct PendingCommentTarget: Equatable {
    let kind: CommentTargetKind
    var highlightRect: CGRect
    var isExplicitDrag: Bool = false
    let urlPath: String?
    let viewport: [Int]?
    let selector: String?
    let role: String?
    let label: String?
    let textExcerpt: String?
    let page: Int?
    let normalizedRect: [Double]?
    let snapshotPNG: Data?

    /// Short display hint inside the popover (sanitized; never leaks outside `<untrusted-page-context>`).
    var displayHint: String {
        if let label, !label.isEmpty { return label }
        if let role, !role.isEmpty { return role }
        if kind == .pdf, let page { return "Page \(page)" }
        return kind == .image ? "Selected region" : "Selected element"
    }
}

/// Floating comment popover + highlight ring matching `v2-W.png` and `design/STYLE.md`.
///
/// Design rules:
/// - Neutral `Palette.surfaceRaised` card with `Palette.hairline` border.
/// - Single `Palette.brand` focus ring on the selected target.
/// - User previews exact message before sending when batching, or sends directly on "Send".
struct CommentPopoverOverlay: View {
    let target: PendingCommentTarget
    let containerSize: CGSize
    @Binding var noteText: String
    let stagedCount: Int
    var autoFocus: Bool = true
    let onAddToBatch: () -> Void
    let onSendNow: () -> Void
    let onCancel: () -> Void

    @FocusState private var fieldFocused: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Single violet selection ring pinned exactly to the tapped element (v2-W.png).
            if target.highlightRect.width >= 4 && target.highlightRect.height >= 4 {
                RoundedRectangle(cornerRadius: Radius.tile, style: .continuous)
                    .strokeBorder(Palette.brand, lineWidth: Size.focusRing)
                    .frame(width: target.highlightRect.width, height: target.highlightRect.height)
                    .offset(x: target.highlightRect.minX, y: target.highlightRect.minY)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            popoverCard
                .frame(width: min(300, max(220, containerSize.width - Space.screenInset * 2)))
                .position(popoverCenter)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            if autoFocus {
                fieldFocused = true
            }
        }
    }

    private var popoverCenter: CGPoint {
        let cardWidth = min(300, max(220, containerSize.width - Space.screenInset * 2))
        let cardHeight: CGFloat = 112
        let margin = Space.screenInset

        let preferredX = target.highlightRect.maxX + cardWidth / 2 + Space.stackLarge
        let x: CGFloat
        if preferredX + cardWidth / 2 <= containerSize.width - margin {
            x = preferredX
        } else {
            x = min(max(target.highlightRect.midX, cardWidth / 2 + margin), containerSize.width - cardWidth / 2 - margin)
        }

        let belowY = target.highlightRect.maxY + cardHeight / 2 + Space.stackMedium
        let aboveY = target.highlightRect.minY - cardHeight / 2 - Space.stackMedium
        let y: CGFloat
        if belowY + cardHeight / 2 <= containerSize.height - Size.tabBar - margin {
            y = belowY
        } else if aboveY - cardHeight / 2 >= margin {
            y = aboveY
        } else {
            y = max(cardHeight / 2 + margin, min(containerSize.height / 2, containerSize.height - cardHeight / 2 - margin))
        }
        return CGPoint(x: x, y: y)
    }

    private var popoverCard: some View {
        VStack(alignment: .leading, spacing: Space.stackMedium) {
            TextField("What should change?", text: $noteText, axis: .vertical)
                .font(Typography.app(TypeStyle.PillDetail.size))
                .foregroundStyle(Palette.text)
                .lineLimit(1...4)
                .focused($fieldFocused)
                .accessibilityIdentifier("comment-popover-input")

            HStack(spacing: Space.stackMedium) {
                Text(target.displayHint)
                    .font(Typography.app(TypeStyle.CardSubtitle.size))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Button("Cancel", action: onCancel)
                    .font(Typography.app(TypeStyle.PillDetail.size))
                    .foregroundStyle(Palette.textDim)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("comment-popover-cancel")

                Button("Add", action: onAddToBatch)
                    .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                    .foregroundStyle(Palette.brand)
                    .buttonStyle(.plain)
                    .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("comment-popover-add")

                Button(action: onSendNow) {
                    Text(stagedCount > 0 ? "Review" : "Send")
                        .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                        .foregroundStyle(Palette.ground)
                        .padding(.horizontal, Space.stackLarge)
                        .padding(.vertical, Space.stackSmall)
                        .background(Palette.text, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && stagedCount == 0)
                .accessibilityIdentifier("comment-popover-send")
            }
        }
        .padding(Space.stackLarge)
        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comment-popover")
    }
}

/// Review sheet shown before sending a comment batch (`SPEC-step3-4` §4 & §5 #10).
///
/// Ordinary people see their comments, each small cropped picture, Remove, Send, and Cancel.
/// The exact wire text the agent receives stays behind a closed "What the agent gets" fold.
struct CommentBatchPreviewSheet: View {
    @Binding var draft: CommentDraft
    let onSend: () -> Void
    let onDismiss: () -> Void

    @State private var showAgentPayload = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Space.stackLarge) {
                    if draft.isEmpty {
                        Text("No comments left.")
                            .font(Typography.app(TypeStyle.Empty.size))
                            .foregroundStyle(Palette.textDim)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, Space.screenInset)
                    } else {
                        VStack(spacing: Space.stackMedium) {
                            ForEach(draft.items) { item in
                                commentRow(item)
                            }
                        }

                        DisclosureGroup("What the agent gets", isExpanded: $showAgentPayload) {
                            Text(draft.formattedMessage())
                                .font(Typography.machine(TypeStyle.CardSubtitle.size))
                                .foregroundStyle(Palette.textDim)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Space.stackLarge)
                                .background(Palette.surface, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                                        .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
                                )
                                .padding(.top, Space.stackSmall)
                                .accessibilityIdentifier("comment-preview-payload")
                        }
                        .font(Typography.app(TypeStyle.PillDetail.size, .medium))
                        .foregroundStyle(Palette.textDim)
                        .tint(Palette.textDim)
                        .accessibilityIdentifier("comment-preview-agent-fold")
                    }
                }
                .padding(Space.screenInset)
            }
            .background(Palette.ground)
            .navigationTitle("Review comments")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDismiss)
                        .accessibilityIdentifier("comment-preview-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        onSend()
                    }
                    .fontWeight(.semibold)
                    .disabled(draft.isEmpty)
                    .accessibilityIdentifier("comment-preview-send")
                }
            }
        }
    }

    private func commentRow(_ item: CommentItem) -> some View {
        let attachment = draft.attachments.first(where: { $0.name == item.attachmentName })
        return HStack(alignment: .top, spacing: Space.stackLarge) {
            if let data = attachment?.pngData, let img = UIImage(data: data) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 72, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.tile, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.tile, style: .continuous)
                            .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
                    )
            }

            VStack(alignment: .leading, spacing: Space.stackSmall) {
                Text(item.note)
                    .font(Typography.app(TypeStyle.PillDetail.size))
                    .foregroundStyle(Palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack {
                    Spacer(minLength: 0)
                    Button("Remove") {
                        draft.remove(id: item.id)
                    }
                    .font(Typography.app(TypeStyle.CardSubtitle.size, .medium))
                    .foregroundStyle(Palette.textDim)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("comment-preview-remove-\(item.id)")
                }
            }
        }
        .padding(Space.stackLarge)
        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comment-preview-row-\(item.id)")
    }
}

/// Renders a SwiftUI view snapshot natively for PDF / image comment crops (`SPEC-step3-4` §4 & §9.8).
@MainActor
enum NativeViewCropCapture {
    /// Captures the current key window's visible region corresponding to `rectInWindow`.
    static func captureCrop(in view: UIView?, rect: CGRect) -> Data? {
        guard let view, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        let clamped = rect.intersection(view.bounds)
        guard !clamped.isNull, clamped.width >= 8, clamped.height >= 8 else { return nil }
        let renderer = UIGraphicsImageRenderer(size: clamped.size)
        let image = renderer.image { ctx in
            ctx.cgContext.translateBy(x: -clamped.minX, y: -clamped.minY)
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        return image.pngData()
    }
}
