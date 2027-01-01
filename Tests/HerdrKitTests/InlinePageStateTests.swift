import XCTest
@testable import HerdrKit

final class InlinePageStateTests: XCTestCase {

    // MARK: - InlinePageController

    func testStartsInactiveAndTogglesSinglePage() {
        var controller = InlinePageController()
        let key = InlinePageKey(replyID: "r1", fileID: "p1::site/shop.html")

        XCTAssertNil(controller.active)
        XCTAssertFalse(controller.isShowing(key))
        XCTAssertNil(controller.activeFileID(in: "r1"))

        XCTAssertTrue(controller.toggle(key))
        XCTAssertEqual(controller.active, key)
        XCTAssertTrue(controller.isShowing(key))
        XCTAssertEqual(controller.activeFileID(in: "r1"), key.fileID)
        XCTAssertNil(controller.activeFileID(in: "r2"))

        XCTAssertFalse(controller.toggle(key))
        XCTAssertNil(controller.active)
        XCTAssertFalse(controller.isShowing(key))
    }

    func testStartingSecondPageHidesFirst() {
        var controller = InlinePageController()
        let first = InlinePageKey(replyID: "r1", fileID: "p1::site/shop.html")
        let second = InlinePageKey(replyID: "r1", fileID: "p1::site/planner.html")
        let otherReply = InlinePageKey(replyID: "r2", fileID: "p1::site/shop.html")

        XCTAssertTrue(controller.toggle(first))
        XCTAssertTrue(controller.isShowing(first))

        XCTAssertTrue(controller.toggle(second))
        XCTAssertFalse(controller.isShowing(first))
        XCTAssertTrue(controller.isShowing(second))
        XCTAssertEqual(controller.activeFileID(in: "r1"), second.fileID)

        XCTAssertTrue(controller.toggle(otherReply))
        XCTAssertFalse(controller.isShowing(second))
        XCTAssertNil(controller.activeFileID(in: "r1"))
        XCTAssertEqual(controller.activeFileID(in: "r2"), otherReply.fileID)
    }

    func testHideAndTranscriptPruningStopActivePage() {
        var controller = InlinePageController()
        let key = InlinePageKey(replyID: "r1", fileID: "p1::site/shop.html")
        controller.toggle(key)

        controller.hideIfMissing(validReplyIDs: ["r1", "r2"])
        XCTAssertEqual(controller.active, key, "still visible in transcript")

        controller.hideIfMissing(validReplyIDs: ["r2", "r3"])
        XCTAssertNil(controller.active, "reply left transcript")

        controller.toggle(key)
        controller.hide()
        XCTAssertNil(controller.active)
    }

    // MARK: - InlinePagePolicy

    func testEligibilityRequiresPageKindFileAccessAndSafePath() {
        let page = ChatFile.fromPath("site/shop.html", paneId: "w9:p1", hostId: "h1")
        let pdf = ChatFile.fromPath("reports/december.pdf", paneId: "w9:p1", hostId: "h1")
        let secret = ChatFile.fromPath(".env.html", paneId: "w9:p1", hostId: "h1")
        let traversal = ChatFile.fromPath("../outside/index.html", paneId: "w9:p1", hostId: "h1")
        let blockedSystem = ChatFile.fromPath("/etc/index.html", paneId: "w9:p1", hostId: "h1")

        XCTAssertTrue(InlinePagePolicy.canShowInline(file: page, canOpenFiles: true, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: page, canOpenFiles: false, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: pdf, canOpenFiles: true, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: secret, canOpenFiles: true, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: traversal, canOpenFiles: true, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: blockedSystem, canOpenFiles: true, agentWorkingDirectory: "/root/herdr"))
    }

    // MARK: - InlinePageLayout

    func testHeightClampBetweenMinAndSixtyPercentOfChatHeight() {
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 800), 480)
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 1000), 600)
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 0), InlinePageLayout.fallbackMaxHeight)
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 200), InlinePageLayout.minHeight)

        // Unknown / invalid content height falls back to default height without inner scroll.
        XCTAssertEqual(
            InlinePageLayout.clampedHeight(contentHeight: nil, chatHeight: 800),
            .init(height: InlinePageLayout.defaultHeight, scrollsInternally: false)
        )
        XCTAssertEqual(
            InlinePageLayout.clampedHeight(contentHeight: .nan, chatHeight: 800),
            .init(height: InlinePageLayout.defaultHeight, scrollsInternally: false)
        )
        XCTAssertEqual(
            InlinePageLayout.clampedHeight(contentHeight: 0, chatHeight: 800),
            .init(height: InlinePageLayout.defaultHeight, scrollsInternally: false)
        )

        // Short page clamps up to minHeight and does not scroll internally.
        XCTAssertEqual(
            InlinePageLayout.clampedHeight(contentHeight: 90, chatHeight: 800),
            .init(height: InlinePageLayout.minHeight, scrollsInternally: false)
        )

        // Medium page matches its content height without inner scroll.
        XCTAssertEqual(
            InlinePageLayout.clampedHeight(contentHeight: 320.2, chatHeight: 800),
            .init(height: 321, scrollsInternally: false)
        )

        // Tall page caps at 60% of chat height and enables inner scrolling.
        XCTAssertEqual(
            InlinePageLayout.clampedHeight(contentHeight: 900, chatHeight: 800),
            .init(height: 480, scrollsInternally: true)
        )

        // Sub-point jitter is ignored.
        XCTAssertFalse(InlinePageLayout.heightChangedSignificantly(from: 240, to: 240.4))
        XCTAssertTrue(InlinePageLayout.heightChangedSignificantly(from: 240, to: 241))
    }
}
