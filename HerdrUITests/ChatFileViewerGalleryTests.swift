import XCTest

/// Captures screenshots of `ChatFileCard`, `ChatFileThumbnail`, and every `ChatFileViewer`
/// kind/state on iPhone and iPad using invented in-app fixtures (`ScreenshotMock.fileViewers`).
final class ChatFileViewerGalleryTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private static let fixtures = [
        "cards-and-thumbnails",
        "pdf-report",
        "sheet-csv",
        "svg-diagram",
        "image-sample",
        "text-markdown",
        "text-source",
        "audio-sample",
        "broken-file",
        "unsupported-archive",
    ]

    func testCaptureFileViewerFixtures() {
        for fixture in Self.fixtures {
            let app = XCUIApplication.launched(
                mock: "fileviewers",
                environment: ["HERDR_FILE_VIEWER_FIXTURE": fixture]
            )
            let container = app.descendants(matching: .any)["chat-file-viewer-gallery-\(fixture)"]
            XCTAssertTrue(
                container.exists(within: 15),
                "Fixture \(fixture) must render"
            )
            if fixture == "sheet-csv" {
                let firstRow = app.staticTexts["1 Dec"].firstMatch
                XCTAssertTrue(firstRow.exists(within: 10))
                XCTAssertLessThan(firstRow.frame.midY, app.frame.height / 3,
                                  "The header must leave room for the first rows")
            }
            if fixture == "svg-diagram" {
                let diagram = app.webViews.images["SVG diagram"].firstMatch
                XCTAssertTrue(diagram.exists(within: 10), "Wait for the embedded image, not just the gallery")
                XCTAssertGreaterThan(diagram.frame.height, 40, "The diagram must have a visible drawing area")
            }
            if fixture == "broken-file" || fixture == "unsupported-archive" {
                XCTAssertTrue(
                    app.buttons["chat-file-save-button"].exists(within: 10),
                    "Fixture \(fixture) must show the Save button"
                )
            }
            attach(app, "file-viewer-\(fixture)")
        }
    }
}
