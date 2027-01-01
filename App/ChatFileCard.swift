import HerdrKit
import SwiftUI

/// Neutral file card shown inside an agent's reply (`v2-A.png`).
/// Shows a miniature `ChatFileThumbnail`, title, short metadata subtitle ("PDF, 2 pages"),
/// and an open arrow. One tap opens the file in the side panel; interactive pages can also
/// show inline directly under their card via "Show here" / "Hide".
struct ChatFileCard: View {
    let file: ChatFile
    var pageCount: Int? = nil
    var durationSeconds: Double? = nil
    var previewData: Data? = nil
    var onOpen: ((ChatFile) -> Void)? = nil
    var isShowingInline: Bool = false
    var onToggleInline: (() -> Void)? = nil

    @Environment(\.openChatFile) private var envOpenChatFile
    @Environment(\.chatTextScale) private var textScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var stacksInlineAction: Bool {
        dynamicTypeSize.isAccessibilitySize || textScale >= 1.35
    }

    private var subtitle: String {
        file.cardSubtitle(pageCount: pageCount, durationSeconds: durationSeconds)
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
    }

    private func openFile() {
        if let onOpen {
            onOpen(file)
        } else {
            envOpenChatFile?(file)
        }
    }

    private var openButtonContent: some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            ChatFileThumbnail(file: file, style: .card, data: previewData)

            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(file.title)
                    .font(Typography.app(DesignTokens.Text.CardTitle.size * textScale, DesignTokens.Text.CardTitle.weight))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(subtitle)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale, DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.up.right")
                .font(.system(size: DesignTokens.Size.icon - 4, weight: .medium))
                .foregroundStyle(Palette.textDim)
        }
    }

    private var openActionButton: some View {
        Button(action: openFile) {
            openButtonContent
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(file.title), \(subtitle)")
        .accessibilityHint("Opens in side panel")
        .accessibilityIdentifier("chat-file-card-\(file.id)")
    }

    private func inlineToggleButton(action: @escaping () -> Void) -> some View {
        let label = isShowingInline ? "Hide" : "Show here"
        return Button(label, action: action)
            .buttonStyle(.capsule(.secondary, .compact, textScale: textScale))
            .accessibilityLabel(label)
            .accessibilityIdentifier("chat-file-show-here")
    }

    var body: some View {
        if let onToggleInline {
            Group {
                if stacksInlineAction {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                        openActionButton
                            .frame(maxWidth: .infinity, alignment: .leading)
                        inlineToggleButton(action: onToggleInline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(spacing: DesignTokens.Space.stackMedium) {
                        openActionButton
                            .frame(maxWidth: .infinity, alignment: .leading)
                        inlineToggleButton(action: onToggleInline)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackMedium)
            .background(Palette.surface, in: cardShape)
            .overlay(cardShape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        } else {
            Button(action: openFile) {
                openButtonContent
                    .padding(.horizontal, DesignTokens.Space.stackLarge)
                    .padding(.vertical, DesignTokens.Space.stackMedium)
                    .background(Palette.surface, in: cardShape)
                    .overlay(cardShape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
                    .contentShape(cardShape)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(file.title), \(subtitle)")
            .accessibilityHint("Opens in side panel")
            .accessibilityIdentifier("chat-file-card-\(file.id)")
        }
    }
}

/// Vertical stack of reply file cards for files named in a single agent reply.
struct ChatFileCardsList: View {
    let files: [ChatFile]
    var onOpen: ((ChatFile) -> Void)? = nil
    var activeInlineFileID: String? = nil
    var chatHeight: CGFloat = 0
    var onToggleInline: ((ChatFile) -> Void)? = nil
    var onInlineHeightChange: (() -> Void)? = nil

    @Environment(\.chatFileSourceProvider) private var chatFileSourceProvider
    @Environment(\.chatFileWorkingDirectory) private var agentWorkingDirectory

    var body: some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                ForEach(files) { file in
                    let source = onToggleInline != nil ? chatFileSourceProvider?(file) : nil
                    let canShowInline = onToggleInline != nil
                        && source != nil
                        && InlinePagePolicy.canShowInline(
                            file: file,
                            canOpenFiles: true,
                            agentWorkingDirectory: agentWorkingDirectory
                        )
                    let isShowing = canShowInline && activeInlineFileID == file.id

                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                        ChatFileCard(
                            file: file,
                            onOpen: onOpen,
                            isShowingInline: isShowing,
                            onToggleInline: canShowInline ? { onToggleInline?(file) } : nil
                        )

                        if isShowing, let source {
                            InteractivePageInlineCard(
                                file: file,
                                assetLoader: .rangeSource(source),
                                agentWorkingDirectory: agentWorkingDirectory,
                                chatHeight: chatHeight,
                                onHeightChange: onInlineHeightChange
                            )
                        }
                    }
                }
            }
        }
    }
}
