import HerdrKit
import SwiftUI
import UIKit

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias TypeStyle = DesignTokens.Text

/// Adds Step 4 touch & Apple Pencil Comment Mode (`herdrup#1555`) around any `ChatFileViewer`
/// for PDFs, images, and pages — without modifying `ChatFileViewer.swift` itself.
struct DocumentCommentStage<Content: View>: View {
    let file: ChatFile
    let viewerControls: [ViewerControl]
    let onSendComment: ((_ text: String, _ attachments: [CommentAttachment]) -> Void)?
    @ViewBuilder let content: () -> Content

    @State private var commentMode = false
    @State private var pendingTarget: PendingCommentTarget?
    @State private var pendingNote = ""
    @State private var draft = CommentDraft()
    @State private var showBatchPreview = false
    @State private var hostViewRef = HostUIViewRef()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var commentKind: CommentTargetKind? {
        switch file.kind {
        case .pdf: return .pdf
        case .image: return .image
        case .page: return .page
        default: return nil
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                content()
                    .background(HostViewIntrospector(ref: hostViewRef))

                if commentMode && pendingTarget == nil, let kind = commentKind {
                    CommentTouchCaptureView { rect, _, _, _ in
                        captureDocumentSelection(kind: kind, rect: rect, containerSize: geo.size)
                    }
                    .accessibilityIdentifier("document-comment-overlay")
                }

                if let target = pendingTarget {
                    CommentPopoverOverlay(
                        target: target,
                        containerSize: geo.size,
                        noteText: $pendingNote,
                        stagedCount: draft.items.count,
                        onAddToBatch: { commitPendingComment(sendOrReview: false) },
                        onSendNow: { commitPendingComment(sendOrReview: true) },
                        onCancel: {
                            pendingTarget = nil
                            pendingNote = ""
                        }
                    )
                }

                floatingControlsBar
                    .padding(.bottom, Space.screenInset)
                    .animation(reduceMotion ? nil : AppMotion.fade(reduceMotion: false), value: viewerControls.count)
            }
            .onChange(of: geo.size) { _, nextSize in
                guard var target = pendingTarget,
                      let norm = target.normalizedRect, norm.count == 4,
                      nextSize.width > 0, nextSize.height > 0
                else { return }
                target.highlightRect = CGRect(
                    x: CGFloat(norm[0]) * nextSize.width,
                    y: CGFloat(norm[1]) * nextSize.height,
                    width: CGFloat(norm[2]) * nextSize.width,
                    height: CGFloat(norm[3]) * nextSize.height
                )
                pendingTarget = target
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showBatchPreview) {
            CommentBatchPreviewSheet(
                draft: $draft,
                onSend: {
                    guard let onSendComment else { return }
                    let message = draft.formattedMessage()
                    let attachments = draft.attachments
                    showBatchPreview = false
                    draft.clear()
                    commentMode = false
                    onSendComment(message, attachments)
                },
                onDismiss: { showBatchPreview = false }
            )
        }
        .onChange(of: file.id) { _, _ in
            commentMode = false
            pendingTarget = nil
            pendingNote = ""
            draft.clear()
        }
        .onChange(of: commentMode) { _, active in
            if !active {
                pendingTarget = nil
                pendingNote = ""
            }
        }
    }

    @ViewBuilder
    private var floatingControlsBar: some View {
        if commentKind != nil || !viewerControls.isEmpty {
            HStack(spacing: Space.stackSmall) {
                if !viewerControls.isEmpty {
                    SidePanelFloatingControls(controls: viewerControls)
                }
                if commentKind != nil {
                    commentToggleCapsule
                }
            }
        }
    }

    private var commentToggleCapsule: some View {
        HStack(spacing: Space.stackSmall) {
            if !draft.isEmpty {
                Button {
                    showBatchPreview = true
                } label: {
                    Text("\(draft.items.count)")
                        .font(Typography.app(TypeStyle.CountPill.size, .bold))
                        .foregroundStyle(Palette.onAccent)
                        .monospacedDigit()
                        .padding(.horizontal, Space.stackMedium)
                        .frame(minHeight: Size.control - 6)
                        .background(Palette.brand, in: Capsule())
                }
                .accessibilityLabel("Review \(draft.items.count) comments")
                .accessibilityIdentifier("document-comment-review-batch")
            }

            Button {
                commentMode.toggle()
            } label: {
                HStack(spacing: Space.stackSmall) {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                        .font(.system(size: TypeStyle.PillDetail.size, weight: .semibold))
                    Text("Comment")
                        .font(Typography.app(TypeStyle.PillDetail.size, .semibold))
                }
                .foregroundStyle(commentMode ? Palette.ground : Palette.text)
                .padding(.horizontal, Space.stackLarge)
                .frame(minHeight: Size.control)
                .background(commentMode ? Palette.text : Palette.surfaceRaised, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Palette.hairline, lineWidth: Size.hairline)
                )
            }
            .accessibilityLabel(commentMode ? "Exit comment mode" : "Comment")
            .accessibilityAddTraits(commentMode ? .isSelected : [])
            .accessibilityIdentifier("document-comment-toggle")
        }
        .buttonStyle(.plain)
    }

    private func captureDocumentSelection(kind: CommentTargetKind, rect: CGRect, containerSize: CGSize) {
        let w = max(1, containerSize.width)
        let h = max(1, containerSize.height)
        let norm = [
            Double(max(0, min(1, rect.minX / w))),
            Double(max(0, min(1, rect.minY / h))),
            Double(max(0, min(1, rect.width / w))),
            Double(max(0, min(1, rect.height / h))),
        ]
        let png = NativeViewCropCapture.captureCrop(in: hostViewRef.view, rect: rect)
        let pageNum: Int? = (kind == .pdf) ? inferredCurrentPage : nil

        pendingNote = ""
        pendingTarget = PendingCommentTarget(
            kind: kind,
            highlightRect: rect,
            urlPath: nil,
            viewport: nil,
            selector: nil,
            role: nil,
            label: file.title,
            textExcerpt: nil,
            page: pageNum,
            normalizedRect: norm,
            snapshotPNG: png
        )
    }

    private var inferredCurrentPage: Int {
        if let indicator = viewerControls.first(where: { $0.id == "pdf-page" || $0.id == "page-indicator" }),
           let raw = indicator.value?.split(separator: " ").first,
           let parsed = Int(raw), parsed >= 1 {
            return parsed
        }
        return 1
    }

    private func commitPendingComment(sendOrReview: Bool) {
        guard let target = pendingTarget else { return }
        let wasEmptyBatch = draft.isEmpty
        let trimmed = pendingNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let nextID = (draft.items.map(\.id).max() ?? 0) + 1
            let attachmentName = "comment-\(nextID).png"
            let item = CommentItem(
                id: nextID,
                kind: target.kind,
                note: trimmed,
                urlPath: target.urlPath,
                viewport: target.viewport,
                selector: target.selector,
                role: target.role,
                label: target.label,
                textExcerpt: target.textExcerpt,
                rect: nil,
                normalizedRect: target.normalizedRect,
                page: target.page,
                attachmentName: attachmentName
            )
            let attachment = target.snapshotPNG.map { CommentAttachment(name: attachmentName, pngData: $0) }
            draft.append(item: item, attachment: attachment)
        }
        pendingTarget = nil
        pendingNote = ""
        guard sendOrReview, !draft.isEmpty else { return }
        if wasEmptyBatch {
            // Single comment with Send goes out directly without opening the batch review sheet.
            guard let onSendComment else { return }
            let message = draft.formattedMessage()
            let attachments = draft.attachments
            draft.clear()
            commentMode = false
            onSendComment(message, attachments)
        } else {
            showBatchPreview = true
        }
    }
}

private final class HostUIViewRef {
    weak var view: UIView?
}

private struct HostViewIntrospector: UIViewRepresentable {
    let ref: HostUIViewRef

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        ref.view = uiView.superview ?? uiView
    }
}
