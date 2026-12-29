import HerdrKit
import SwiftUI

/// Neutral file card shown inside an agent's reply (`v2-A.png`).
/// Shows a miniature `ChatFileThumbnail`, title, short metadata subtitle ("PDF, 2 pages"),
/// and an open arrow. One tap opens the file in the side panel.
struct ChatFileCard: View {
    let file: ChatFile
    var pageCount: Int? = nil
    var durationSeconds: Double? = nil
    var previewData: Data? = nil
    var onOpen: ((ChatFile) -> Void)? = nil

    @Environment(\.openChatFile) private var envOpenChatFile

    private var subtitle: String {
        file.cardSubtitle(pageCount: pageCount, durationSeconds: durationSeconds)
    }

    var body: some View {
        Button {
            if let onOpen {
                onOpen(file)
            } else {
                envOpenChatFile?(file)
            }
        } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                ChatFileThumbnail(file: file, style: .card, data: previewData)

                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    Text(file.title)
                        .font(Typography.app(DesignTokens.Text.CardTitle.size, DesignTokens.Text.CardTitle.weight))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(subtitle)
                        .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: DesignTokens.Size.icon - 4, weight: .medium))
                    .foregroundStyle(Palette.textDim)
            }
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackMedium)
            .background(
                Palette.surface,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
            )
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(file.title), \(subtitle)")
        .accessibilityHint("Opens in side panel")
        .accessibilityIdentifier("chat-file-card-\(file.id)")
    }
}

/// Vertical stack of reply file cards for files named in a single agent reply.
struct ChatFileCardsList: View {
    let files: [ChatFile]
    var onOpen: ((ChatFile) -> Void)? = nil

    var body: some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                ForEach(files) { file in
                    ChatFileCard(file: file, onOpen: onOpen)
                }
            }
        }
    }
}
