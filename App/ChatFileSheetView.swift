import HerdrKit
import SwiftUI

@MainActor @Observable
private final class ChatFileSheetState {
    var selectedSheetIndex = 0
    var copied = false
}

/// Native virtualized table viewer for CSV, TSV, and parsed multi-sheet spreadsheets.
/// Features a frozen header row, horizontal scrolling, sheet switcher (when multiple sheets),
/// and `LazyVStack` row virtualization for large files.
struct ChatFileSheetView: View {
    let document: ChatTableDocument
    let rawText: String
    var onControlsChange: ([ViewerControl]) -> Void

    @State private var state = ChatFileSheetState()

    private var activeSheet: ChatTableSheet? {
        guard document.sheets.indices.contains(state.selectedSheetIndex) else {
            return document.sheets.first
        }
        return document.sheets[state.selectedSheetIndex]
    }

    var body: some View {
        VStack(spacing: 0) {
            if document.sheets.count > 1 {
                sheetSwitcherBar
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }

            if let note = document.truncationNote {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                    Text(note)
                        .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                        .foregroundStyle(Palette.textDim)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DesignTokens.Space.screenInset)
                .padding(.vertical, DesignTokens.Space.stackSmall)
                .background(Palette.surface)
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }

            if let sheet = activeSheet, !sheet.headers.isEmpty {
                tableGrid(sheet)
            } else {
                Text("Empty table")
                    .font(Typography.app(DesignTokens.Text.Empty.size))
                    .foregroundStyle(Palette.textDim)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.ground)
        .accessibilityIdentifier("chat-file-sheet-view")
        .onAppear { publishControls() }
        .onChange(of: state.selectedSheetIndex) { _, _ in publishControls() }
        .onChange(of: state.copied) { _, _ in publishControls() }
    }

    private var sheetSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DesignTokens.Space.stackSmall) {
                ForEach(Array(document.sheets.enumerated()), id: \.element.id) { index, sheet in
                    let selected = index == state.selectedSheetIndex
                    Button {
                        state.selectedSheetIndex = index
                    } label: {
                        Text(sheet.name)
                            .font(Typography.app(DesignTokens.Text.PillDetail.size, selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Palette.onAccent : Palette.textDim)
                            .padding(.horizontal, DesignTokens.Space.stackLarge)
                            .padding(.vertical, DesignTokens.Space.stackSmall)
                            .background(selected ? Palette.brand : Palette.surface, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(
                                    selected ? Color.clear : Palette.hairline,
                                    lineWidth: DesignTokens.Size.hairline
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackMedium)
        }
        .background(Palette.ground)
    }

    private func tableGrid(_ sheet: ChatTableSheet) -> some View {
        let widths = computeColumnWidths(for: sheet)
        let totalWidth = widths.reduce(0, +)

        return ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                // Frozen header row
                HStack(spacing: 0) {
                    ForEach(0..<sheet.columnCount, id: \.self) { col in
                        let title = col < sheet.headers.count ? sheet.headers[col] : ""
                        Text(title)
                            .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                            .foregroundStyle(Palette.text)
                            .lineLimit(2)
                            .frame(width: widths[col], alignment: .leading)
                            .padding(.horizontal, DesignTokens.Space.stackLarge)
                            .padding(.vertical, DesignTokens.Space.stackMedium)
                        if col < sheet.columnCount - 1 {
                            Rectangle().fill(Palette.hairlineQuiet).frame(width: DesignTokens.Size.hairline)
                        }
                    }
                }
                // The vertical separators must not take half the sheet's height.
                .fixedSize(horizontal: false, vertical: true)
                .background(Palette.surfaceRaised)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Palette.hairline).frame(height: DesignTokens.Size.hairline)
                }

                // Virtualized rows
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(sheet.rows.enumerated()), id: \.offset) { rowIndex, row in
                            HStack(spacing: 0) {
                                ForEach(0..<sheet.columnCount, id: \.self) { col in
                                    let value = col < row.count ? row[col] : ""
                                    Text(value)
                                        .font(Typography.app(DesignTokens.Text.PillDetail.size))
                                        .foregroundStyle(Palette.textDim)
                                        .lineLimit(3)
                                        .frame(width: widths[col], alignment: .leading)
                                        .padding(.horizontal, DesignTokens.Space.stackLarge)
                                        .padding(.vertical, DesignTokens.Space.stackMedium)
                                    if col < sheet.columnCount - 1 {
                                        Rectangle().fill(Palette.hairlineQuiet).frame(width: DesignTokens.Size.hairline)
                                    }
                                }
                            }
                            .background(rowIndex % 2 == 1 ? Palette.surface.opacity(0.45) : Palette.ground)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
                            }
                        }
                    }
                    .frame(minWidth: totalWidth, alignment: .leading)
                }
            }
            .frame(minWidth: totalWidth, alignment: .leading)
        }
    }

    /// Computes bounded column widths from the header and first 40 rows (O(cols) fast pass).
    private func computeColumnWidths(for sheet: ChatTableSheet) -> [CGFloat] {
        let count = sheet.columnCount
        guard count > 0 else { return [] }
        var maxChars = Array(repeating: 6, count: count)
        for col in 0..<min(count, sheet.headers.count) {
            maxChars[col] = max(maxChars[col], sheet.headers[col].count)
        }
        for row in sheet.rows.prefix(40) {
            for col in 0..<min(count, row.count) {
                maxChars[col] = max(maxChars[col], row[col].count)
            }
        }
        return maxChars.map { chars in
            let estimated = CGFloat(chars) * 8.5 + 28
            return min(260, max(88, estimated))
        }
    }

    private func publishControls() {
        let rowCount = activeSheet?.rows.count ?? 0
        let sheetCount = document.sheets.count
        let textToCopy = rawText
        let box = state
        var items: [ViewerControl] = [
            ViewerControl(
                id: "sheet-count",
                label: "\(rowCount) rows",
                icon: "tablecells",
                value: "\(rowCount) rows",
                disabled: true
            ) {},
            ViewerControl(
                id: "sheet-copy",
                label: box.copied ? "Copied" : "Copy table",
                icon: box.copied ? "checkmark" : "doc.on.doc",
                value: box.copied ? "Copied" : nil
            ) { [weak box] in
                CopiedCommandReceipt.shared.record(textToCopy)
                box?.copied = true
            },
        ]
        if sheetCount > 1 {
            items.insert(
                ViewerControl(
                    id: "sheet-next",
                    label: "Next sheet",
                    icon: "square.stack",
                    value: "\(box.selectedSheetIndex + 1)/\(sheetCount)"
                ) { [weak box] in
                    guard let box else { return }
                    box.selectedSheetIndex = (box.selectedSheetIndex + 1) % sheetCount
                },
                at: 0
            )
        }
        onControlsChange(items)
    }
}
