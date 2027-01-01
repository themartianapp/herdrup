#if DEBUG
import Foundation
import HerdrKit
import SwiftUI
import UIKit

/// Invented, self-contained UI fixtures for photographing `ChatFileCard`, `ChatFileThumbnail`,
/// and every `ChatFileViewer` kind/state on iPhone and iPad (`ScreenshotMock.fileViewers`).
///
/// Launch with `HERDR_SCREENSHOT_MOCK=fileviewers` and optional
/// `HERDR_FILE_VIEWER_FIXTURE=<name>` to show a single fixture directly.
enum ChatFileViewerFixtureName: String, CaseIterable, Identifiable {
    case cardsAndThumbnails = "cards-and-thumbnails"
    case pdfReport = "pdf-report"
    case sheetCSV = "sheet-csv"
    case svgDiagram = "svg-diagram"
    case imageSample = "image-sample"
    case textMarkdown = "text-markdown"
    case textSource = "text-source"
    case audioSample = "audio-sample"
    case docxSample = "docx-sample"
    case pptxSample = "pptx-sample"
    case xlsxSample = "xlsx-sample"
    case brokenFile = "broken-file"
    case unsupportedArchive = "unsupported-archive"

    var id: String { rawValue }
}

struct ChatFileViewerGallery: View {
    @State private var selectedFixture: ChatFileViewerFixtureName = {
        if let raw = UITestConfig.environment["HERDR_FILE_VIEWER_FIXTURE"],
           let parsed = ChatFileViewerFixtureName(rawValue: raw)
        {
            return parsed
        }
        return .cardsAndThumbnails
    }()
    @State private var controls: [ViewerControl] = []
    @State private var saveTrigger = 0
    @State private var shareTrigger = 0

    var body: some View {
        VStack(spacing: 0) {
            if selectedFixture != .cardsAndThumbnails {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Spacer(minLength: 0)
                    Button {
                        saveTrigger += 1
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: DesignTokens.Size.icon - 2, weight: .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Save")
                    .accessibilityIdentifier("chat-file-gallery-save")

                    Button {
                        shareTrigger += 1
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: DesignTokens.Size.icon - 2, weight: .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share")
                    .accessibilityIdentifier("chat-file-gallery-share")
                }
                .padding(.horizontal, DesignTokens.Space.screenInset)
                .padding(.vertical, DesignTokens.Space.stackSmall)
            }
            fixtureStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    if !controls.isEmpty {
                        floatingControlsBar
                            .padding(.bottom, DesignTokens.Space.screenInset)
                    }
                }
        }
        .background(Palette.ground.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-file-viewer-gallery-\(selectedFixture.rawValue)")
    }

    @ViewBuilder
    private var fixtureStage: some View {
        switch selectedFixture {
        case .cardsAndThumbnails:
            cardsAndThumbnailsFixture
        case .pdfReport:
            ChatFileViewer(
                file: Self.pdfFile,
                controls: $controls,
                preloadedData: Self.makeSamplePDF(),
                saveTrigger: saveTrigger,
                shareTrigger: shareTrigger
            )
        case .sheetCSV:
            ChatFileViewer(
                file: Self.csvFile,
                controls: $controls,
                preloadedData: Data(Self.sampleCSV.utf8)
            )
        case .svgDiagram:
            ChatFileViewer(
                file: Self.svgFile,
                controls: $controls,
                preloadedData: Data(Self.sampleSVGWithScript.utf8)
            )
        case .imageSample:
            ChatFileViewer(
                file: Self.pngFile,
                controls: $controls,
                preloadedData: Self.makeSamplePNG()
            )
        case .textMarkdown:
            ChatFileViewer(
                file: Self.markdownFile,
                controls: $controls,
                preloadedData: Data(Self.sampleMarkdown.utf8)
            )
        case .textSource:
            ChatFileViewer(
                file: Self.sourceFile,
                controls: $controls,
                preloadedData: Data(Self.sampleSwift.utf8)
            )
        case .audioSample:
            ChatFileViewer(
                file: Self.audioFile,
                controls: $controls,
                preloadedData: Self.makeSampleWAV(),
                saveTrigger: saveTrigger,
                shareTrigger: shareTrigger
            )
        case .docxSample:
            ChatFileViewer(
                file: Self.docxFile,
                controls: $controls,
                preloadedData: Self.makeSampleDOCX(),
                saveTrigger: saveTrigger,
                shareTrigger: shareTrigger
            )
        case .pptxSample:
            ChatFileViewer(
                file: Self.slidesFile,
                controls: $controls,
                preloadedData: Self.makeSamplePPTX(),
                saveTrigger: saveTrigger,
                shareTrigger: shareTrigger
            )
        case .xlsxSample:
            ChatFileViewer(
                file: Self.xlsxFile,
                controls: $controls,
                preloadedData: Self.makeSampleXLSX(),
                saveTrigger: saveTrigger,
                shareTrigger: shareTrigger
            )
        case .brokenFile:
            ChatFileViewer(
                file: Self.brokenPDFFile,
                controls: $controls,
                preloadedData: Data("corrupted-not-a-pdf-header".utf8)
            )
        case .unsupportedArchive:
            ChatFileViewer(
                file: Self.archiveFile,
                controls: $controls,
                preloadedData: Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00])
            )
        }
    }

    private var cardsAndThumbnailsFixture: some View {
        let pdfBytes = Self.makeSamplePDF()
        let csvBytes = Data(Self.sampleCSV.utf8)
        let pngBytes = Self.makeSamplePNG()
        let now = Date(timeIntervalSince1970: 1_766_850_000)

        return ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.screenInset) {
                Text("REPLY CARDS")
                    .font(Typography.microLabel)
                    .foregroundStyle(Palette.textFaint)

                VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                    ChatFileCard(file: Self.pdfFile, pageCount: 2, previewData: pdfBytes)
                    ChatFileCard(file: Self.csvFile, previewData: csvBytes)
                    ChatFileCard(file: Self.docxFile)
                    ChatFileCard(file: Self.slidesFile)
                    ChatFileCard(file: Self.audioFile, durationSeconds: 18)
                    ChatFileCard(file: Self.videoFile, durationSeconds: 42)
                    ChatFileCard(file: Self.archiveFile)
                }

                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)

                Text("MADE IN THIS CHAT")
                    .font(Typography.microLabel)
                    .foregroundStyle(Palette.textFaint)

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: DesignTokens.Space.stackLarge),
                        GridItem(.flexible(), spacing: DesignTokens.Space.stackLarge),
                    ],
                    spacing: DesignTokens.Space.screenInset
                ) {
                    tileCell(file: Self.pdfFile, data: pdfBytes, subtitle: Self.pdfFile.startPageSubtitle(now: now))
                    tileCell(file: Self.csvFile, data: csvBytes, subtitle: Self.csvFile.startPageSubtitle(now: now))
                    tileCell(file: Self.pngFile, data: pngBytes, subtitle: Self.pngFile.startPageSubtitle(now: now))
                    tileCell(file: Self.videoFile, data: nil, subtitle: Self.videoFile.startPageSubtitle(durationSeconds: 42, now: now))
                }
            }
            .padding(DesignTokens.Space.screenInset)
        }
    }

    private func tileCell(file: ChatFile, data: Data?, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            ChatFileThumbnail(file: file, style: .tile, data: data)
            Text(file.title)
                .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
            Text(subtitle)
                .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
        }
    }

    /// Minimal floating capsule bar showing the `ViewerControl`s reported by `ChatFileViewer`.
    private var floatingControlsBar: some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            ForEach(controls) { control in
                Button {
                    control.run()
                } label: {
                    HStack(spacing: DesignTokens.Space.stackTight) {
                        if !control.icon.isEmpty {
                            Image(systemName: control.icon)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        if let value = control.value {
                            Text(value)
                                .font(Typography.app(DesignTokens.Text.PillDetail.size, .medium))
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(control.disabled ? Palette.textFaint : Palette.text)
                    .padding(.horizontal, DesignTokens.Space.stackMedium)
                    .frame(height: DesignTokens.Size.control)
                }
                .buttonStyle(.plain)
                .disabled(control.disabled)
                .accessibilityLabel(control.label)
            }
        }
        .padding(.horizontal, DesignTokens.Space.stackMedium)
        .background(Palette.surfaceRaised, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .accessibilityIdentifier("chat-file-viewer-controls")
    }

    // MARK: - Invented Fixture Metadata & Generators

    private static let nowMs: Int64 = 1_766_850_000_000

    private static let pdfFile = ChatFile(
        id: "fix-pdf",
        title: "Shop report December",
        path: "reports/shop-report-december.pdf",
        kind: .pdf,
        mime: "application/pdf",
        size: 48_200,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let csvFile = ChatFile(
        id: "fix-csv",
        title: "Orders December",
        path: "data/orders-december.csv",
        kind: .sheet,
        mime: "text/csv",
        size: 12_480,
        namedAt: nowMs - 86_400_000,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let docxFile = ChatFile(
        id: "fix-docx",
        title: "Seasonal catalog brief",
        path: "docs/seasonal-catalog-brief.docx",
        kind: .document,
        mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        size: 84_100,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let slidesFile = ChatFile(
        id: "fix-slides",
        title: "Quarterly review deck",
        path: "decks/quarterly-review.pptx",
        kind: .slides,
        mime: "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        size: 1_240_000,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let xlsxFile = ChatFile(
        id: "fix-xlsx",
        title: "December workbook",
        path: "data/december-workbook.xlsx",
        kind: .sheet,
        mime: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        size: 18_400,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let svgFile = ChatFile(
        id: "fix-svg",
        title: "Sales sparkline",
        path: "charts/sales-sparkline.svg",
        kind: .image,
        mime: "image/svg+xml",
        size: 1_200,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let pngFile = ChatFile(
        id: "fix-png",
        title: "Shelf layout",
        path: "images/shelf-layout.png",
        kind: .image,
        mime: "image/png",
        size: 24_000,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let markdownFile = ChatFile(
        id: "fix-md",
        title: "Release notes.md",
        path: "docs/release-notes.md",
        kind: .text,
        mime: "text/markdown",
        size: 1_820,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let sourceFile = ChatFile(
        id: "fix-swift",
        title: "OrderSummary.swift",
        path: "Sources/OrderSummary.swift",
        kind: .text,
        mime: "text/plain",
        size: 940,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let audioFile = ChatFile(
        id: "fix-audio",
        title: "Store chime sample",
        path: "audio/store-chime.wav",
        kind: .audio,
        mime: "audio/wav",
        size: 64_044,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let videoFile = ChatFile(
        id: "fix-video",
        title: "Studio video",
        path: "clips/studio-video.mp4",
        kind: .video,
        mime: "video/mp4",
        size: 6_400_000,
        namedAt: nowMs - 3 * 86_400_000,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let brokenPDFFile = ChatFile(
        id: "fix-broken",
        title: "Damaged export",
        path: "reports/damaged-export.pdf",
        kind: .pdf,
        mime: "application/pdf",
        size: 26,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    private static let archiveFile = ChatFile(
        id: "fix-zip",
        title: "export-bundle.zip",
        path: "dist/export-bundle.zip",
        kind: .archive,
        mime: "application/zip",
        size: 2_450_000,
        namedAt: nowMs,
        exists: true,
        paneId: "%1",
        hostId: "fixture"
    )

    static let sampleCSV: String = {
        var lines = ["Date,Product,Category,Quantity,Paid"]
        let products = [
            ("Gift box, large", "Bundles", "€45"),
            ("Gift box, small", "Bundles", "€25"),
            ("Ceramic mug", "Home", "€18"),
            ("Candle set", "Home", "€25"),
            ("Linen apron", "Kitchen", "€32"),
        ]
        for day in 1...30 {
            let item = products[(day - 1) % products.count]
            lines.append("\(day) Dec,\"\(item.0)\",\(item.1),\((day % 4) + 1),\(item.2)")
        }
        return lines.joined(separator: "\n")
    }()

    private static let sampleSVGWithScript = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 140">
      <script>window.alert('blocked')</script>
      <rect x="0" y="0" width="320" height="140" rx="12" fill="#1D2038"/>
      <rect x="28" y="80" width="36" height="40" rx="6" fill="#454B75"/>
      <rect x="84" y="64" width="36" height="56" rx="6" fill="#454B75"/>
      <rect x="140" y="50" width="36" height="70" rx="6" fill="#5A6194"/>
      <rect x="196" y="38" width="36" height="82" rx="6" fill="#A79FF5"/>
      <rect x="252" y="20" width="36" height="100" rx="6" fill="#7A6FF0"/>
    </svg>
    """

    private static let sampleMarkdown = """
    # December summary

    December was the strongest month of the year. Gift boxes made up almost half of all sales.

    - **Total sales:** €12,480
    - **Orders:** 312
    - **Average order:** €40

    ## Next steps

    Order gift boxes earlier next quarter so stock stays ahead of weekend demand.
    """

    private static let sampleSwift = """
    struct OrderSummary: Equatable {
        let month: String
        let orderCount: Int
        let totalCents: Int

        var averageCents: Int {
            guard orderCount > 0 else { return 0 }
            return totalCents / orderCount
        }
    }
    """

    /// Generates a real 2-page PDF in memory so `PDFKit` renders pages and text search works.
    static func makeSamplePDF() -> Data {
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: bounds)
        return renderer.pdfData { ctx in
            // PDF paper stays white even when the surrounding app is in dark mode.
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: UIColor.black,
            ]
            let subtitleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 14, weight: .regular),
                .foregroundColor: UIColor.darkGray,
            ]
            let bodyAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 15, weight: .regular),
                .foregroundColor: UIColor.black,
            ]

            ctx.beginPage()
            "Shop report".draw(at: CGPoint(x: 56, y: 56), withAttributes: titleAttrs)
            "December 2026".draw(at: CGPoint(x: 56, y: 94), withAttributes: subtitleAttrs)
            "December was the strongest month of the year. Gift boxes made up almost half of all sales."
                .draw(in: CGRect(x: 56, y: 140, width: 500, height: 80), withAttributes: bodyAttrs)

            ctx.beginPage()
            "Best sellers".draw(at: CGPoint(x: 56, y: 56), withAttributes: titleAttrs)
            "Gift box, large — 96 sold\nGift box, small — 71 sold\nCandle set — 64 sold\nCeramic mug — 58 sold"
                .draw(in: CGRect(x: 56, y: 112, width: 500, height: 160), withAttributes: bodyAttrs)
        }
    }

    private static func makeSamplePNG() -> Data {
        let size = CGSize(width: 480, height: 300)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { ctx in
            UIColor(red: 0.11, green: 0.13, blue: 0.22, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.48, green: 0.44, blue: 0.94, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: 40, y: 60, width: 400, height: 180), cornerRadius: 16).fill()
        }
        return image.pngData() ?? Data()
    }

    /// Generates a valid 1-second 16-bit PCM mono WAV sine tone (440 Hz) in memory.
    private static func makeSampleWAV() -> Data {
        let sampleRate: UInt32 = 16_000
        let sampleCount = Int(sampleRate)
        let dataSize = UInt32(sampleCount * 2)
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36 + dataSize))
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        for i in 0..<sampleCount {
            let t = Double(i) / Double(sampleRate)
            let sample = Int16(sin(2.0 * .pi * 440.0 * t) * 8000.0)
            appendLE(sample)
        }
        return data
    }

    /// Minimal valid invented OOXML `.docx` built in memory for QuickLook simulator checks.
    static func makeSampleDOCX() -> Data {
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """
        let document = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>
            <w:p><w:r><w:t>Seasonal Catalog Brief</w:t></w:r></w:p>
            <w:p><w:r><w:t>Invented winter gift box summary: 312 orders in December.</w:t></w:r></w:p>
          </w:body>
        </w:document>
        """
        return makeStoredZip([
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("word/document.xml", Data(document.utf8)),
        ])
    }

    /// Minimal valid invented OOXML `.pptx` built in memory for QuickLook simulator checks.
    static func makeSamplePPTX() -> Data {
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
          <Override PartName="/ppt/slides/slide1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
        </Relationships>
        """
        let pres = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <p:sldIdLst><p:sldId id="256" r:id="rId1"/></p:sldIdLst>
          <p:sldSz cx="9144000" cy="6858000"/>
        </p:presentation>
        """
        let presRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/>
        </Relationships>
        """
        let slide1 = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree>
            <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
            <p:grpSpPr/>
            <p:sp>
              <p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>
              <p:spPr><a:xfrm><a:off x="914400" y="914400"/><a:ext cx="7315200" cy="1828800"/></a:xfrm></p:spPr>
              <p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>Quarterly Review Deck — 312 Orders</a:t></a:r></a:p></p:txBody>
            </p:sp>
          </p:spTree></p:cSld>
        </p:sld>
        """
        return makeStoredZip([
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("ppt/presentation.xml", Data(pres.utf8)),
            ("ppt/_rels/presentation.xml.rels", Data(presRels.utf8)),
            ("ppt/slides/slide1.xml", Data(slide1.utf8)),
        ])
    }

    /// Minimal valid invented OOXML `.xlsx` built in memory for QuickLook simulator checks.
    static func makeSampleXLSX() -> Data {
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
        let workbook = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets><sheet name="December" sheetId="1" r:id="rId1"/></sheets>
        </workbook>
        """
        let wbRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
        </Relationships>
        """
        let sheet1 = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>
            <row r="1"><c r="A1" t="inlineStr"><is><t>Item</t></is></c><c r="B1" t="inlineStr"><is><t>Orders</t></is></c></row>
            <row r="2"><c r="A2" t="inlineStr"><is><t>Gift box</t></is></c><c r="B2"><v>140</v></c></row>
            <row r="3"><c r="A3" t="inlineStr"><is><t>Candle set</t></is></c><c r="B3"><v>98</v></c></row>
          </sheetData>
        </worksheet>
        """
        return makeStoredZip([
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("xl/workbook.xml", Data(workbook.utf8)),
            ("xl/_rels/workbook.xml.rels", Data(wbRels.utf8)),
            ("xl/worksheets/sheet1.xml", Data(sheet1.utf8)),
        ])
    }

    /// Minimal uncompressed (STORE, method 0) ZIP archive writer for invented OOXML fixtures.
    private static func makeStoredZip(_ entries: [(String, Data)]) -> Data {
        func crc32(_ bytes: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in bytes {
                crc ^= UInt32(b)
                for _ in 0..<8 {
                    crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
                }
            }
            return ~crc
        }
        func appendLE<T: FixedWidthInteger>(_ out: inout Data, _ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        var archive = Data()
        var central = Data()
        for (name, body) in entries {
            let nameData = Data(name.utf8)
            let checksum = crc32(body)
            let localOffset = UInt32(archive.count)
            // Local file header
            appendLE(&archive, UInt32(0x0403_4B50))
            appendLE(&archive, UInt16(20)) // version needed
            appendLE(&archive, UInt16(0))  // flags
            appendLE(&archive, UInt16(0))  // compression = STORE
            appendLE(&archive, UInt16(0))  // mod time
            appendLE(&archive, UInt16(0))  // mod date
            appendLE(&archive, checksum)
            appendLE(&archive, UInt32(body.count))
            appendLE(&archive, UInt32(body.count))
            appendLE(&archive, UInt16(nameData.count))
            appendLE(&archive, UInt16(0))  // extra len
            archive.append(nameData)
            archive.append(body)

            // Central directory header
            appendLE(&central, UInt32(0x0201_4B50))
            appendLE(&central, UInt16(20)) // version made by
            appendLE(&central, UInt16(20)) // version needed
            appendLE(&central, UInt16(0))  // flags
            appendLE(&central, UInt16(0))  // STORE
            appendLE(&central, UInt16(0))  // mod time
            appendLE(&central, UInt16(0))  // mod date
            appendLE(&central, checksum)
            appendLE(&central, UInt32(body.count))
            appendLE(&central, UInt32(body.count))
            appendLE(&central, UInt16(nameData.count))
            appendLE(&central, UInt16(0))  // extra len
            appendLE(&central, UInt16(0))  // comment len
            appendLE(&central, UInt16(0))  // disk start
            appendLE(&central, UInt16(0))  // internal attrs
            appendLE(&central, UInt32(0))  // external attrs
            appendLE(&central, localOffset)
            central.append(nameData)
        }
        let centralOffset = UInt32(archive.count)
        archive.append(central)
        // End of central directory
        appendLE(&archive, UInt32(0x0605_4B50))
        appendLE(&archive, UInt16(0))
        appendLE(&archive, UInt16(0))
        appendLE(&archive, UInt16(entries.count))
        appendLE(&archive, UInt16(entries.count))
        appendLE(&archive, UInt32(central.count))
        appendLE(&archive, centralOffset)
        appendLE(&archive, UInt16(0))
        return archive
    }
}
#endif
