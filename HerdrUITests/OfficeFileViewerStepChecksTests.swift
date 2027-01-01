import XCTest

/// Step 2 (#1551) verification checks for Office file viewers (`.docx`, `.pptx`, `.xlsx`)
/// and system Save / Share / Open-in sheets on iPhone and iPad.
final class OfficeFileViewerStepChecksTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    /// Invented `.docx`, `.pptx`, and `.xlsx` files open cleanly in the built-in QuickLook
    /// viewer on iPhone and iPad without showing an error state.
    func testOfficeFilesOpenInBuiltInQuickLookViewer() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let fixtures = ["docx-sample", "pptx-sample", "xlsx-sample"]
        for fixture in fixtures {
            let app = XCUIApplication.launched(
                mock: "fileviewers",
                environment: ["HERDR_FILE_VIEWER_FIXTURE": fixture]
            )
            let container = app.descendants(matching: .any)["chat-file-viewer-gallery-\(fixture)"].firstMatch
            XCTAssertTrue(container.exists(within: 15), "gallery fixture \(fixture) must render")

            let quickLook = app.descendants(matching: .any)["chat-file-quicklook-view"].firstMatch
            XCTAssertTrue(
                quickLook.exists(within: 12),
                "\(fixture) must open in the built-in QuickLook viewer: \(app.debugDescription)"
            )
            XCTAssertFalse(
                app.descendants(matching: .any)["chat-file-viewer-error-message"].exists,
                "\(fixture) must not fall back to an error message"
            )
            quickLook.waitForSettledFrame()
            attach(app, "step2-1551-\(fixture)-\(device)")
            app.terminate()
        }
    }

    /// Tapping Save brings up the system document exporter, and tapping Share brings up
    /// the system Share / Open-in sheet (`UIActivityViewController`).
    func testSaveAndShareBringUpSystemSheets() {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let app = XCUIApplication.launched(
            mock: "fileviewers",
            environment: ["HERDR_FILE_VIEWER_FIXTURE": "docx-sample"]
        )
        let quickLook = app.descendants(matching: .any)["chat-file-quicklook-view"].firstMatch
        XCTAssertTrue(quickLook.exists(within: 12), "docx-sample must load before testing Save/Share")

        // 1. Save brings up the system file exporter sheet.
        let saveButton = app.buttons["chat-file-gallery-save"].firstMatch
        XCTAssertTrue(saveButton.exists(within: 5))
        saveButton.tap()

        let cancelExport = app.buttons["Cancel"].firstMatch
        let moveOrSave = app.buttons.matching(
            NSPredicate(format: "label IN %@", ["Save", "Move", "Done"])
        ).firstMatch
        let exporterAppeared = poll(8, every: 0.2) { cancelExport.exists || moveOrSave.exists }
        XCTAssertTrue(exporterAppeared, "Save must present the system document exporter sheet")
        attach(app, "step2-1551-save-sheet-\(device)")
        if cancelExport.exists {
            cancelExport.tap()
            _ = cancelExport.gone(within: 5)
        }

        // 2. Share brings up the system UIActivityViewController (Share / Open in).
        let shareButton = app.buttons["chat-file-gallery-share"].firstMatch
        XCTAssertTrue(shareButton.exists(within: 5))
        shareButton.tap()

        let activityList = app.otherElements["ActivityListView"].firstMatch
        let copyAction = app.buttons["Copy"].firstMatch
        let closeShare = app.buttons["Close"].firstMatch
        let shareAppeared = poll(8, every: 0.2) { activityList.exists || copyAction.exists || closeShare.exists }
        XCTAssertTrue(shareAppeared, "Share must present the system Share / Open-in sheet")
        attach(app, "step2-1551-share-sheet-\(device)")
        if closeShare.exists {
            closeShare.tap()
        }
    }
}
