import Foundation
import XCTest
@testable import HerdrKit

final class TranscriptAttachmentTests: XCTestCase {
    private func turn(_ text: String) throws -> TranscriptTurn {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "attachment-prompt", "ts_ms": 123, "kind": "user", "author": "owner", "text": text
        ])
        let entry = try JSONDecoder().decode(TranscriptEntry.self, from: data)
        return try XCTUnwrap(TranscriptGrouping.turns([entry]).first)
    }

    func testBatchBecomesAFileBundleWithoutLosingTheCaption() throws {
        let caption = "Compare these.\n\nKeep the [notes] too."
        let wire = GramAttachmentPrompt.text(caption, delivered: [
            .init(name: "first draft.pdf", isImage: false, messageID: "gram-first"),
            .init(name: "screen (2).png", isImage: true, messageID: "gram-second")
        ])
        let grouped = try turn(wire)
        let bundle = try XCTUnwrap(grouped.attachmentPrompt)
        XCTAssertEqual(bundle.caption, caption)
        XCTAssertEqual(bundle.files.map(\.name), ["first draft.pdf", "screen (2).png"])
        XCTAssertEqual(bundle.files.map(\.messageID), ["gram-first", "gram-second"])
        XCTAssertEqual(bundle.files.map(\.isImage), [false, true])
        XCTAssertEqual(grouped.promptText, wire, "the source text must remain intact")
    }

    func testTrailingWhitespaceTheTerminalAddedStillBecomesAFileBundle() throws {
        let wire = GramAttachmentPrompt.text("", delivered: [
            .init(name: "image-a.png", isImage: true, messageID: "gram-1a2885f5908-171ea5-c3"),
            .init(name: "image-b.png", isImage: true, messageID: "gram-1a2885f6ea1-171ea5-c5")
        ])
        for text in [wire + " ", wire + "\n", wire + " \n"] {
            let bundle = try XCTUnwrap(try turn(text).attachmentPrompt)
            XCTAssertEqual(bundle.files.map(\.messageID), ["gram-1a2885f5908-171ea5-c3", "gram-1a2885f6ea1-171ea5-c5"])
        }
    }

    func testDownloadPathsMapBackToTheirGramMessageOnly() {
        XCTAssertEqual(GramAttachmentPrompt.messageID(forDownloadPath: "/tmp/herdr-photo-gram-1a2885f6ea1-171ea5-c5.png"),
                       "gram-1a2885f6ea1-171ea5-c5")
        XCTAssertEqual(GramAttachmentPrompt.messageID(forDownloadPath: "/tmp/herdr-file-gram-x_1"), "gram-x_1")
        for path in ["/tmp/herdr-photo-gram-.png", "/tmp/herdr-photo-gram-a/../b.png", "/tmp/herdr-photo-gram-a.png/x",
                     "/tmp/other-gram-a.png", "/root/herdr-photo-gram-a.png", "/tmp/herdr-photo-gram-a.", "/tmp/herdr-photo-x.png"] {
            XCTAssertNil(GramAttachmentPrompt.messageID(forDownloadPath: path), path)
        }
    }

    func testSinglePhotoWithoutCaptionRetainsItsDownloadIdentity() throws {
        let wire = GramAttachmentPrompt.text("", delivered: [
            .init(name: "image.JPEG", isImage: true, messageID: "gram-photo")
        ])
        let bundle = try XCTUnwrap(try turn(wire).attachmentPrompt)
        XCTAssertEqual(bundle.caption, "")
        XCTAssertEqual(bundle.files.map(\.messageID), ["gram-photo"])
        XCTAssertEqual(bundle.files.map(\.isImage), [true])
    }

    func testModifiedEnvelopeAndOrdinaryInstructionsStayVisibleAsText() throws {
        let wire = GramAttachmentPrompt.text("Read this", delivered: [
            .init(name: "report.txt", isImage: false, messageID: "gram-report")
        ])
        for text in [
            wire.replacingOccurrences(of: " -o /tmp/", with: " -o /private/"),
            wire + "\nDo not hide this sentence.",
            "Use `herdr gram get-file gram-report -o /tmp/report.txt` to download it."
        ] {
            let grouped = try turn(text)
            XCTAssertNil(grouped.attachmentPrompt)
            XCTAssertEqual(grouped.promptText, text)
        }
    }

    func testDuplicateAndNonIdentifierReferencesDoNotBecomeDownloadButtons() throws {
        let duplicate = GramAttachmentPrompt.text("", delivered: [
            .init(name: "a.txt", isImage: false, messageID: "gram-same"),
            .init(name: "b.txt", isImage: false, messageID: "gram-same")
        ])
        let malformed = GramAttachmentPrompt.text("", delivered: [
            .init(name: "a.txt", isImage: false, messageID: "gram-foo;bar")
        ])
        XCTAssertNil(try turn(duplicate).attachmentPrompt)
        XCTAssertNil(try turn(malformed).attachmentPrompt)
    }

    func testCollapsedVisibleCountFitsWithinStripWidth() {
        func image(_ i: Int) -> TranscriptAttachment {
            TranscriptAttachment(id: "img-\(i)", name: "img-\(i).png", isImage: true, messageID: "gram-i\(i)")
        }
        func file(_ i: Int) -> TranscriptAttachment {
            TranscriptAttachment(id: "file-\(i)", name: "doc-\(i).pdf", isImage: false, messageID: "gram-f\(i)")
        }

        // Compact width (iPhone): maxWidth 296, image/overflow 58, file 108, spacing 6.
        // 3 images + 2 more: 3*58 + 3*6 + 58 = 250 <= 296 -> shows 3 (+2).
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [image(1), image(2), image(3), image(4), image(5)],
                maxWidth: 296, imageWidth: 58, fileWidth: 108, overflowWidth: 58, spacing: 6
            ),
            3
        )
        // 3 files: 3*108 + 2*6 = 336 > 296 -> shrinks to 2 (+1 file: 2*108 + 2*6 + 58 = 286 <= 296).
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1), file(2), file(3)],
                maxWidth: 296, imageWidth: 58, fileWidth: 108, overflowWidth: 58, spacing: 6
            ),
            2
        )
        // 4 files: 2*108 + 2*6 + 58 = 286 <= 296 -> shows 2 (+2 files).
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1), file(2), file(3), file(4)],
                maxWidth: 296, imageWidth: 58, fileWidth: 108, overflowWidth: 58, spacing: 6
            ),
            2
        )
        // 2 files: 2*108 + 6 = 222 <= 296 -> shows both without overflow.
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1), file(2)],
                maxWidth: 296, imageWidth: 58, fileWidth: 108, overflowWidth: 58, spacing: 6
            ),
            2
        )
        // 1 file + 2 images + 1 more: 108+58+58+18+58 = 300 > 296 -> shows 2 (+2 files: 236 <= 296).
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1), image(1), image(2), image(3)],
                maxWidth: 296, imageWidth: 58, fileWidth: 108, overflowWidth: 58, spacing: 6
            ),
            2
        )

        // Regular width (iPad): maxWidth 480, image/overflow 68, file 132, spacing 6.
        // 3 files (no overflow): 3*132 + 2*6 = 408 <= 480 -> shows all 3.
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1), file(2), file(3)],
                maxWidth: 480, imageWidth: 68, fileWidth: 132, overflowWidth: 68, spacing: 6
            ),
            3
        )
        // 4 files: 3*132 + 3*6 + 68 = 482 > 480 -> shrinks to 2 (+2 files: 344 <= 480).
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1), file(2), file(3), file(4)],
                maxWidth: 480, imageWidth: 68, fileWidth: 132, overflowWidth: 68, spacing: 6
            ),
            2
        )
        // Single tile wider than maxWidth must return 1 instead of trapping.
        XCTAssertEqual(
            TranscriptAttachment.collapsedVisibleCount(
                for: [file(1)],
                maxWidth: 80, imageWidth: 58, fileWidth: 108, overflowWidth: 58, spacing: 6
            ),
            1
        )
    }
}
