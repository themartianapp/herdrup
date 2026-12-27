import HerdrKit
import SwiftUI

/// A `:::stats` block: a row of facts with top/bottom and vertical hairlines, matching
/// `v2-A.png` (`.facts`). At most 4 items in a row, then wraps; narrows cleanly on compact
/// widths and large Dynamic Type sizes.
struct ChatStatsView: View {
    let title: String?
    let items: [ChatStatItem]
    let tone: ChatMarkdownTone

    @Environment(\.chatTextScale) private var chatTextScale
    @State private var availableWidth: CGFloat = 0

    private var textScale: CGFloat { chatTextScale * tone.scale }

    private var columnsPerRow: Int {
        guard availableWidth > 0 else { return min(max(1, items.count), 3) }
        let minCellWidth = max(112, 118 * textScale * Typography.scale)
        let fitting = max(1, Int(floor(availableWidth / minCellWidth)))
        return min(4, min(items.count, fitting))
    }

    private var rows: [[ChatStatItem]] {
        let cols = max(1, columnsPerRow)
        var result: [[ChatStatItem]] = []
        var index = 0
        while index < items.count {
            let end = min(index + cols, items.count)
            result.append(Array(items[index..<end]))
            index = end
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            if let title {
                ChatInlineText(markdown: title, size: 15 * textScale, weight: .semibold, dim: tone.dim)
                    .foregroundStyle(tone.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                Rectangle().fill(Palette.hairlineQuiet).frame(maxWidth: .infinity).frame(height: 1)
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, rowItems in
                    if rowIndex > 0 {
                        Rectangle().fill(Palette.hairlineQuiet).frame(maxWidth: .infinity).frame(height: 1)
                    }
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(Array(rowItems.enumerated()), id: \.offset) { colIndex, item in
                            if colIndex > 0 {
                                Rectangle()
                                    .fill(Palette.hairlineQuiet)
                                    .frame(width: 1)
                                    .padding(.vertical, 4)
                            }
                            statCell(item, isFirst: colIndex == 0)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Rectangle().fill(Palette.hairlineQuiet).frame(maxWidth: .infinity).frame(height: 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .padding(.vertical, DesignTokens.Space.stackTight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-markdown-stats")
    }

    private func statCell(_ item: ChatStatItem, isFirst: Bool) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            if let before = item.before {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(before)
                        .font(Typography.app(15 * textScale, .medium))
                        .monospacedDigit()
                        .foregroundStyle(Palette.textDim)
                    Text("→")
                        .font(Typography.app(14 * textScale))
                        .foregroundStyle(Palette.textFaint)
                    Text(item.value)
                        .font(Typography.app(20 * textScale, .semibold))
                        .monospacedDigit()
                        .foregroundStyle(tone.ink)
                }
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(item.value)
                    .font(Typography.app(20 * textScale, .semibold))
                    .monospacedDigit()
                    .foregroundStyle(tone.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ChatInlineText(markdown: item.label, size: 14 * textScale, dim: tone.dim)
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .padding(.leading, isFirst ? 0 : DesignTokens.Space.screenInset)
        .padding(.trailing, DesignTokens.Space.stackMedium)
        .accessibilityElement(children: .combine)
    }
}

/// A `:::steps` block: a checklist with status icons (`✓`, `✗`, `○`).
struct ChatStepsView: View {
    let title: String?
    let items: [ChatStepItem]
    let tone: ChatMarkdownTone

    @Environment(\.chatTextScale) private var chatTextScale
    private var textScale: CGFloat { chatTextScale * tone.scale }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            if let title {
                ChatInlineText(markdown: title, size: 15 * textScale, weight: .semibold, dim: tone.dim)
                    .foregroundStyle(tone.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                        Image(systemName: iconName(for: item.status))
                            .font(.system(size: 14 * textScale * Typography.scale, weight: .semibold))
                            .foregroundStyle(iconColor(for: item.status))
                            .accessibilityLabel(statusLabel(for: item.status))
                        ChatInlineText(markdown: item.text, size: 15.5 * textScale, dim: tone.dim)
                            .foregroundStyle(item.status == .pending ? Palette.textDim : tone.ink)
                            .lineSpacing(2.5 * textScale)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.depth) * 18)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, DesignTokens.Space.stackTight)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-markdown-steps")
    }

    private func iconName(for status: ChatStepStatus) -> String {
        switch status {
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .pending: return "circle"
        }
    }

    private func iconColor(for status: ChatStepStatus) -> Color {
        switch status {
        case .done: return Palette.done
        case .failed: return Palette.died
        case .pending: return Palette.textFaint
        }
    }

    private func statusLabel(for status: ChatStepStatus) -> String {
        switch status {
        case .done: return "Done"
        case .failed: return "Failed"
        case .pending: return "Pending"
        }
    }
}

/// A `:::tree` block: a nested list of directories (ending in `/`) and files.
struct ChatTreeView: View {
    let title: String?
    let items: [ChatTreeItem]
    let tone: ChatMarkdownTone

    @Environment(\.chatTextScale) private var chatTextScale
    private var textScale: CGFloat { chatTextScale * tone.scale }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            if let title {
                ChatInlineText(markdown: title, size: 15 * textScale, weight: .semibold, dim: tone.dim)
                    .foregroundStyle(tone.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .center, spacing: DesignTokens.Space.stackSmall) {
                        if item.depth > 0 {
                            HStack(spacing: 14) {
                                ForEach(0..<item.depth, id: \.self) { _ in
                                    Rectangle()
                                        .fill(Palette.hairlineQuiet)
                                        .frame(width: 1, height: 20 * textScale)
                                }
                            }
                            .padding(.leading, 6)
                        }
                        Image(systemName: item.isDirectory ? "folder" : "doc.text")
                            .font(.system(size: 12 * textScale * Typography.scale, weight: .medium))
                            .foregroundStyle(item.isDirectory ? Palette.textDim : Palette.textFaint)
                            .frame(width: 15 * textScale, alignment: .center)
                            .accessibilityHidden(true)
                        Text(item.name)
                            .font(Typography.machine(13.5 * textScale, item.isDirectory ? .semibold : .regular))
                            .foregroundStyle(item.isDirectory ? tone.ink : Palette.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(item.isDirectory ? "Folder \(item.name)" : item.name)
                }
            }
            .padding(.vertical, DesignTokens.Space.stackTight)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-markdown-tree")
    }
}
