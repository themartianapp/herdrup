import HerdrKit
import SwiftUI
import UIKit
import WebKit

private typealias Space = DesignTokens.Space
private typealias Size = DesignTokens.Size
private typealias TypeStyle = DesignTokens.Text

/// Adds Step 4 touch & Apple Pencil Comment Mode (`herdrup#1555`) around any `ChatFileViewer`
/// for PDFs, images, and pages — without modifying `ChatFileViewer.swift` itself.
struct DocumentCommentStage<Content: View>: View {
    let file: ChatFile
    let viewerControls: [ViewerControl]
    let onSendComment: ((_ text: String, _ attachments: [CommentAttachment]) -> Bool)?
    @ViewBuilder let content: () -> Content

    @State private var commentMode = false
    @State private var pendingTarget: PendingCommentTarget?
    @State private var pendingNote = ""
    @State private var draft = CommentDraft()
    @State private var showBatchPreview = false
    @State private var hostViewRef = HostUIViewRef()
    @State private var page = CommentPageRef()
    @State private var nonceTracker = CommentPickNonce()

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
                    .environment(\.commentPage, page)
                    .background(HostViewIntrospector(ref: hostViewRef))

                if commentMode && pendingTarget == nil, let kind = commentKind {
                    CommentTouchCaptureView { rect, tapPoint, isDrag, _ in
                        captureDocumentSelection(kind: kind, rect: rect, containerSize: geo.size)
                        if kind == .page {
                            nameElement(at: tapPoint, isDrag: isDrag, containerSize: geo.size)
                        }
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
                            nonceTracker.clear()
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
                onSend: sendDraft,
                onDismiss: { showBatchPreview = false }
            )
        }
        .onChange(of: file.id) { _, _ in
            nonceTracker.clear()
            commentMode = false
            pendingTarget = nil
            pendingNote = ""
            draft.clear()
        }
        .onChange(of: commentMode) { _, active in
            if !active {
                nonceTracker.clear()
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

    private func normalized(_ rect: CGRect, in size: CGSize) -> [Double] {
        let w = max(1, size.width)
        let h = max(1, size.height)
        return [
            Double(max(0, min(1, rect.minX / w))),
            Double(max(0, min(1, rect.minY / h))),
            Double(max(0, min(1, rect.width / w))),
            Double(max(0, min(1, rect.height / h))),
        ]
    }

    /// Adds what the page has under the finger to the comment that is already on screen, and draws the
    /// outline around it after a tap. The comment box never waits for it: a page that hangs never answers.
    private func nameElement(at tapPoint: CGPoint, isDrag: Bool, containerSize: CGSize) {
        guard let web = page.webView, let stage = hostViewRef.anchor, web.window != nil else { return }
        // The page counts from below the bars it scrolls under.
        let inset = web.scrollView.adjustedContentInset
        let inWeb = stage.convert(tapPoint, to: web)
        let point = CGPoint(x: inWeb.x - inset.left, y: inWeb.y - inset.top)
        let nonce = nonceTracker.issue(at: CommentPickNonce.Point(x: Double(point.x), y: Double(point.y)))
        Task {
            guard let json = await web.commentLocator(at: point, nonce: nonce) else { return }
            // An answer for an earlier tap has an old number and is dropped.
            var tracker = nonceTracker
            guard let picked = CommentPickPayload.accept(
                rawJSON: json, commentModeActive: commentMode, nonceTracker: &tracker
            ) else { return }
            nonceTracker = tracker
            guard let old = pendingTarget else { return }
            var rect = old.highlightRect
            if !isDrag, let found = CommentPickPayload.validatedHighlightRect(
                elementRect: picked.payload.elementRect,
                tapPoint: picked.overlayPoint,
                viewportWidth: Double(web.bounds.width - inset.left - inset.right),
                viewportHeight: Double(web.bounds.height - inset.top - inset.bottom)
            ) {
                rect = stage.convert(
                    CGRect(x: found.x + inset.left, y: found.y + inset.top, width: found.width, height: found.height),
                    from: web
                )
            }
            pendingTarget = PendingCommentTarget(
                kind: .page,
                highlightRect: rect,
                isExplicitDrag: isDrag,
                urlPath: picked.payload.urlPath,
                viewport: old.viewport,
                selector: picked.payload.selector,
                role: picked.payload.role,
                label: picked.payload.label,
                textExcerpt: picked.payload.textExcerpt,
                page: nil,
                normalizedRect: normalized(rect, in: containerSize),
                snapshotPNG: rect == old.highlightRect
                    ? old.snapshotPNG : NativeViewCropCapture.captureCrop(in: hostViewRef.view, rect: rect)
            )
        }
    }

    private func captureDocumentSelection(kind: CommentTargetKind, rect: CGRect, containerSize: CGSize) {
        let norm = normalized(rect, in: containerSize)
        let png = NativeViewCropCapture.captureCrop(in: hostViewRef.view, rect: rect)
        let pageNum: Int? = (kind == .pdf) ? inferredCurrentPage : nil

        pendingNote = ""
        pendingTarget = PendingCommentTarget(
            kind: kind,
            highlightRect: rect,
            urlPath: kind == .page ? "/" : nil,
            viewport: kind == .page ? [Int(containerSize.width.rounded()), Int(containerSize.height.rounded())] : nil,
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
        nonceTracker.clear()
        let wasEmptyBatch = draft.isEmpty
        let trimmed = pendingNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let nextID = (draft.items.map(\.id).max() ?? 0) + 1
            let attachmentName = "comment-\(nextID).png"
            let item = CommentItem(
                id: nextID,
                kind: target.kind,
                note: trimmed,
                filePath: file.path,
                urlPath: target.urlPath,
                viewport: target.viewport,
                selector: target.selector,
                role: target.role,
                label: target.label,
                textExcerpt: target.textExcerpt,
                // A page is measured in points, a document in parts of the whole.
                rect: target.kind == .page
                    ? [target.highlightRect.minX, target.highlightRect.minY,
                       target.highlightRect.width, target.highlightRect.height].map { Int($0.rounded()) }
                    : nil,
                normalizedRect: target.kind == .page ? nil : target.normalizedRect,
                page: target.page,
                attachmentName: attachmentName
            )
            let attachment = target.snapshotPNG.map { CommentAttachment(name: attachmentName, pngData: $0) }
            draft.append(item: item, attachment: attachment)
        }
        pendingTarget = nil
        pendingNote = ""
        guard sendOrReview, !draft.isEmpty else { return }
        if wasEmptyBatch { sendDraft() } else { showBatchPreview = true }
    }

    private func sendDraft() {
        guard onSendComment?(draft.formattedMessage(), draft.attachments) == true else {
            showBatchPreview = true
            return
        }
        showBatchPreview = false
        draft.clear()
        commentMode = false
    }
}

private final class HostUIViewRef {
    weak var view: UIView?
    /// Lies exactly behind the content, so taps on the stage can be placed in the page.
    weak var anchor: UIView?
}

/// The page of an agent that is on screen, so that a comment can ask it what was tapped.
@MainActor final class CommentPageRef {
    weak var webView: WKWebView?
}

private struct CommentPageKey: EnvironmentKey {
    static let defaultValue: CommentPageRef? = nil
}

extension EnvironmentValues {
    var commentPage: CommentPageRef? {
        get { self[CommentPageKey.self] }
        set { self[CommentPageKey.self] = newValue }
    }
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
        ref.anchor = uiView
    }
}
