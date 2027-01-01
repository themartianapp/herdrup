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
            let drawn = showsItsPage(quickLook, within: 45)
            attach(app, "step2-1551-\(fixture)-\(device)")
            XCTAssertTrue(drawn, "\(fixture) must show its white page, not stay black or at Loading: \(app.debugDescription)")
            app.terminate()
        }
    }

    /// Another process draws the document, so the viewer itself is there long before its page is.
    private func showsItsPage(_ viewer: XCUIElement, within timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let image = viewer.screenshot().image.cgImage, isMostlyPaper(image) { return true }
            Thread.sleep(forTimeInterval: 0.5)
        } while Date() < deadline
        return false
    }

    /// The samples are black on white. An empty viewer is black, also while it says "Loading…".
    private func isMostlyPaper(_ image: CGImage) -> Bool {
        let middle = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            .insetBy(dx: CGFloat(image.width) * 0.1, dy: CGFloat(image.height) * 0.15)
        let side = 64
        guard let part = image.cropping(to: middle),
              let context = CGContext(
                  data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
              )
        else { return false }
        context.draw(part, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let pixels = context.data else { return false }
        let grey = UnsafeRawBufferPointer(start: pixels, count: side * side)
        return grey.filter { $0 > 230 }.count * 4 > grey.count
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

        // The exporter's own button: the gallery's button is labelled "Save" too.
        let exporterSave = app.buttons["DOCPicker.actionButton"].firstMatch
        XCTAssertTrue(
            exporterSave.waitForHittable(timeout: 12),
            "Save must present the system document exporter sheet"
        )
        attach(app, "step2-1551-save-sheet-\(device)")

        // iPhone opens the exporter inside a folder; Cancel is one level up, behind Browse.
        let cancelExport = app.buttons["Cancel"].firstMatch
        if !cancelExport.waitForHittable(timeout: 2) {
            let browse = app.buttons["BackButton"].firstMatch
            XCTAssertTrue(browse.waitForHittable(timeout: 5), "the exporter must offer Cancel or a way back to it")
            browse.tap()
        }
        XCTAssertTrue(cancelExport.waitForHittable(timeout: 6), "the exporter must offer Cancel")
        cancelExport.tap()
        XCTAssertTrue(cancelExport.gone(within: 6), "Cancel must close the exporter")

        // 2. Share brings up the system UIActivityViewController (Share / Open in).
        let shareButton = app.buttons["chat-file-gallery-share"].firstMatch
        XCTAssertTrue(shareButton.waitForHittable(timeout: 5))
        shareButton.tap()

        XCTAssertTrue(app.shareSheetIsShown(within: 12), "Share must present the system Share / Open-in sheet")
        attach(app, "step2-1551-share-sheet-\(device)")
        XCTAssertTrue(app.closeShareSheet(), "the Share sheet must close")
        XCTAssertTrue(shareButton.waitForHittable(timeout: 5), "closing the Share sheet must uncover the viewer")
    }
}
