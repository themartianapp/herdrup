#if DEBUG
import Foundation
import HerdrKit

/// Invented DEBUG fixtures for capturing Mac evidence screenshots of the Step 2 side panel
/// (`v2-A.png` report view and `v2-H.png` "Made in this chat" start page) on iPhone and iPad.
/// Activated via launch env `HERDR_SIDE_PANEL_FIXTURE=report` or `HERDR_SIDE_PANEL_FIXTURE=start`.
@MainActor
enum SidePanelFixture {
    case report
    case start

    static var current: SidePanelFixture? {
        switch UITestConfig.environment["HERDR_SIDE_PANEL_FIXTURE"]?.lowercased() {
        case "report": return .report
        case "start": return .start
        default: return nil
        }
    }

    var files: [ChatFile] {
        let now = Date()
        let todayMs = Int64(now.timeIntervalSince1970 * 1000)
        let yesterdayMs = Int64(now.addingTimeInterval(-86_400).timeIntervalSince1970 * 1000)
        let threeDaysAgoMs = Int64(now.addingTimeInterval(-3 * 86_400).timeIntervalSince1970 * 1000)
        return [
            ChatFile(
                id: "fixture-shop-report",
                title: "Shop report",
                path: "reports/shop-report-december.pdf",
                kind: .pdf,
                mime: "application/pdf",
                size: 248_320,
                namedAt: todayMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
            ChatFile(
                id: "fixture-shop-website",
                title: "Website",
                path: "site/index.html",
                kind: .page,
                mime: "text/html",
                size: 18_420,
                namedAt: todayMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
            ChatFile(
                id: "fixture-orders-december",
                title: "Orders December",
                path: "data/orders-december.csv",
                kind: .sheet,
                mime: "text/csv",
                size: 94_120,
                namedAt: yesterdayMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
            ChatFile(
                id: "fixture-studio-video",
                title: "Studio video",
                path: "media/studio-clip.mp4",
                kind: .video,
                mime: "video/mp4",
                size: 4_820_000,
                namedAt: threeDaysAgoMs,
                exists: true,
                paneId: "w1:p1",
                hostId: "fixture"
            ),
        ]
    }

    func preloadedData(for file: ChatFile) -> Data? {
        switch file.id {
        case "fixture-shop-report":
            return ChatFileViewerGallery.makeSamplePDF()
        case "fixture-orders-december":
            return Data(ChatFileViewerGallery.sampleCSV.utf8)
        case "fixture-shop-website":
            return Data("""
            <!doctype html>
            <html><head><meta charset="utf-8"><title>Shop</title></head>
            <body style="font-family:-apple-system,sans-serif;padding:24px;background:#13162A;color:#F5F5FA;">
            <h1>December shop</h1><p>Gift boxes and winter collection.</p>
            </body></html>
            """.utf8)
        default:
            return nil
        }
    }

    func apply(to tools: ChatTools) {
        switch self {
        case .report:
            let sample = files
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [.file(sample[0]), .file(sample[1])],
                selection: .tab(SidePanelTab.file(sample[0]).id),
                isFullSize: false,
                phoneDetent: .half
            )
        case .start:
            tools.panel = SidePanelState(
                isOpen: true,
                tabs: [],
                selection: .startPage,
                isFullSize: false,
                phoneDetent: .half
            )
        }
    }
}
#endif
