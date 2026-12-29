import HerdrKit
import ImageIO
import PDFKit
import SwiftUI
import UIKit

/// Visual presentation mode for `ChatFileThumbnail`.
enum ChatFileThumbnailStyle: Equatable, Sendable {
    /// Compact vertical document preview used inside `ChatFileCard` in a chat reply (`v2-A.png`).
    case card
    /// Landscape 16:10 tile preview used on the "Made in this chat" start page (`v2-H.png`).
    case tile
}

/// Miniature visual preview for a `ChatFile`.
///
/// Seam signature: `ChatFileThumbnail(file:)` works with zero extra arguments; callers that
/// already hold loaded bytes (e.g. fixtures or cached previews) can pass `data:` for instant
/// page/image rendering without waiting on a network fetch.
struct ChatFileThumbnail: View {
    let file: ChatFile
    var style: ChatFileThumbnailStyle = .tile
    var data: Data? = nil

    @State private var renderedImage: UIImage?
    @State private var tablePreview: ChatTableSheet?

    private var cornerRadius: CGFloat {
        style == .card ? DesignTokens.Radius.badgeSquare : DesignTokens.Radius.tile
    }

    var body: some View {
        ZStack {
            thumbnailBody
        }
        .frame(
            width: style == .card ? 40 : nil,
            height: style == .card ? 50 : nil
        )
        .aspectRatio(style == .tile ? 16.0 / 10.0 : nil, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
        )
        .accessibilityHidden(true)
        .task(id: data?.count ?? -1) {
            await preparePreview()
        }
    }

    @ViewBuilder
    private var thumbnailBody: some View {
        if let renderedImage {
            Image(uiImage: renderedImage)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        } else if file.kind == .sheet, let tablePreview, !tablePreview.headers.isEmpty {
            miniTablePreview(tablePreview)
        } else {
            placeholderPreview
        }
    }

    /// Clean miniature table preview for CSV/TSV sheets (matches `v2-H.png`).
    private func miniTablePreview(_ sheet: ChatTableSheet) -> some View {
        let maxCols = style == .card ? 2 : 3
        let maxRows = style == .card ? 3 : 5
        let cols = Array(sheet.headers.prefix(maxCols))
        let rows = Array(sheet.rows.prefix(maxRows))

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DesignTokens.Space.stackSmall) {
                ForEach(Array(cols.enumerated()), id: \.offset) { _, header in
                    Text(header)
                        .font(Typography.app(style == .card ? 6 : 10, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, style == .card ? 4 : DesignTokens.Space.stackMedium)
            .padding(.vertical, style == .card ? 3 : DesignTokens.Space.stackSmall)
            .background(Palette.surfaceRaised)

            Rectangle().fill(Palette.hairline).frame(height: DesignTokens.Size.hairline)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        ForEach(0..<cols.count, id: \.self) { colIdx in
                            let val = colIdx < row.count ? row[colIdx] : ""
                            Text(val)
                                .font(Typography.app(style == .card ? 5.5 : 9.5))
                                .foregroundStyle(Palette.textDim)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, style == .card ? 4 : DesignTokens.Space.stackMedium)
                    .padding(.vertical, style == .card ? 2 : 4)
                    if rowIdx < rows.count - 1 {
                        Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.surface)
    }

    /// Neutral surface fallback per kind (strictly tokenised; no category color coding).
    @ViewBuilder
    private var placeholderPreview: some View {
        switch file.kind {
        case .video:
            ZStack {
                Palette.groundMachine
                Circle()
                    .fill(Palette.ground.opacity(0.85))
                    .frame(width: style == .card ? 22 : 40, height: style == .card ? 22 : 40)
                    .overlay(
                        Circle().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
                    )
                Image(systemName: "play.fill")
                    .font(.system(size: style == .card ? 9 : 16, weight: .semibold))
                    .foregroundStyle(Palette.text)
                    .offset(x: 1)
            }
        case .audio:
            ZStack {
                Palette.surfaceRaised
                HStack(spacing: style == .card ? 2 : 4) {
                    ForEach([0.35, 0.7, 1.0, 0.55, 0.85, 0.45, 0.65], id: \.self) { level in
                        Capsule()
                            .fill(Palette.textDim)
                            .frame(
                                width: style == .card ? 2 : 4,
                                height: (style == .card ? 20 : 42) * level
                            )
                    }
                }
            }
        case .pdf, .document, .slides:
            // Neutral miniature paper lines so cards match `v2-A.png` even before page 1 renders.
            VStack(alignment: .leading, spacing: style == .card ? 3 : DesignTokens.Space.stackSmall) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Palette.text.opacity(0.85))
                    .frame(width: style == .card ? 22 : 76, height: style == .card ? 3 : 6)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Palette.textFaint.opacity(0.6))
                    .frame(width: style == .card ? 16 : 48, height: style == .card ? 2 : 4)
                Spacer(minLength: style == .card ? 2 : 6)
                ForEach(0..<(style == .card ? 3 : 4), id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Palette.hairline)
                        .frame(
                            width: style == .card
                                ? (idx == 2 ? 18 : 28)
                                : (idx == 3 ? 96 : 132),
                            height: style == .card ? 2 : 4
                        )
                }
                Spacer(minLength: 0)
            }
            .padding(style == .card ? 6 : DesignTokens.Space.stackLarge)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Palette.surfaceRaised)
        default:
            ZStack {
                Palette.surfaceRaised
                VStack(spacing: DesignTokens.Space.stackTight) {
                    Image(systemName: file.kind.symbolName)
                        .font(.system(size: style == .card ? 14 : 24, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                    if style == .tile {
                        Text(file.fileExtension.isEmpty ? file.kind.displayLabel.uppercased() : file.fileExtension.uppercased())
                            .font(Typography.microLabel)
                            .foregroundStyle(Palette.textFaint)
                    }
                }
            }
        }
    }

    private func preparePreview() async {
        guard let data, !data.isEmpty else {
            renderedImage = nil
            tablePreview = nil
            return
        }
        let targetSize: CGSize = style == .card
            ? CGSize(width: 120, height: 150)
            : CGSize(width: 480, height: 300)

        switch file.kind {
        case .pdf:
            let img = await Task.detached(priority: .utility) {
                Self.renderPDFThumbnail(data: data, size: targetSize)
            }.value
            if !Task.isCancelled { renderedImage = img }
        case .image:
            guard !ChatFileKind.isSVG(path: file.path, mime: file.mime) else { return }
            let maxPixel = Int(max(targetSize.width, targetSize.height))
            let img = await Task.detached(priority: .utility) {
                Self.renderImageThumbnail(data: data, maxPixelSize: maxPixel)
            }.value
            if !Task.isCancelled { renderedImage = img }
        case .sheet:
            guard ChatFileKind.isDelimitedTable(path: file.path, mime: file.mime) else { return }
            let filename = file.filename
            let sheet = await Task.detached(priority: .utility) {
                let sample = Data(data.prefix(32 * 1024))
                let limits = ChatFileLimits(maxTableRows: 8, maxTableColumns: 6, maxTableCells: 64)
                return try? ChatTableParser.parseDelimited(data: sample, filename: filename, limits: limits).sheets.first
            }.value
            if !Task.isCancelled { tablePreview = sheet }
        default:
            break
        }
    }

    private nonisolated static func renderPDFThumbnail(data: Data, size: CGSize) -> UIImage? {
        guard let doc = PDFDocument(data: data),
              let page = doc.page(at: 0)
        else { return nil }
        return page.thumbnail(of: size, for: .cropBox)
    }

    private nonisolated static func renderImageThumbnail(data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }
}
