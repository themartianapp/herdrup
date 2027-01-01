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

    func testEligibilityRequiresPageKindAndSafePath() {
        let page = ChatFile.fromPath("site/shop.html", paneId: "w9:p1", hostId: "h1")
        let pdf = ChatFile.fromPath("reports/december.pdf", paneId: "w9:p1", hostId: "h1")
        let secret = ChatFile.fromPath(".env.html", paneId: "w9:p1", hostId: "h1")
        let traversal = ChatFile.fromPath("../outside/index.html", paneId: "w9:p1", hostId: "h1")
        let blockedSystem = ChatFile.fromPath("/etc/index.html", paneId: "w9:p1", hostId: "h1")

        XCTAssertTrue(InlinePagePolicy.canShowInline(file: page, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: pdf, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: secret, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: traversal, agentWorkingDirectory: "/root/herdr"))
        XCTAssertFalse(InlinePagePolicy.canShowInline(file: blockedSystem, agentWorkingDirectory: "/root/herdr"))
    }

    // MARK: - InlinePageFit

    /// Heights the card takes for a page whose content is `content(frame)`, until it rests.
    /// The card starts at its default height in a chat of 800, where it may grow to 480.
    private func heights(
        _ fit: inout InlinePageFit, from start: Double = InlinePageLayout.defaultHeight,
        content: (Double) -> Double, file: StaticString = #filePath, line: UInt = #line
    ) -> [Double] {
        var frame = start
        var taken: [Double] = []
        for _ in 0..<12 {
            guard fit.take(.init(content: content(frame), width: 360, frame: frame)) else { return taken }
            let next = InlinePageLayout.sizing(for: fit, chatHeight: 800).height
            if next != frame { taken.append(next) }
            frame = next
        }
        XCTFail("the height never rests: \(taken)", file: file, line: line)
        return taken
    }

    func testPageOfItsOwnHeightIsShownWholeAndFollowedBothWays() {
        var fit = InlinePageFit()
        XCTAssertEqual(heights(&fit) { _ in 320 }, [320])
        XCTAssertFalse(InlinePageLayout.sizing(for: fit, chatHeight: 800).scrollsInternally)
        XCTAssertEqual(heights(&fit, from: 320) { _ in 420 }, [420], "a fold opened")
        XCTAssertEqual(heights(&fit, from: 420) { _ in 320 }, [320], "and closed")

        var short = InlinePageFit()
        XCTAssertEqual(heights(&short) { _ in 90 }, [90])
    }

    func testPageAsTallAsItsFramePlusSomethingRestsAfterOneStep() {
        for extra in [1.0, 16, 40] {
            var fit = InlinePageFit()
            XCTAssertEqual(heights(&fit) { $0 + extra }, [240 + extra])
            XCTAssertTrue(
                InlinePageLayout.sizing(for: fit, chatHeight: 800).scrollsInternally,
                "what stays below the card's edge must be in reach"
            )
        }
    }

    func testFollowingPageReturnsToItsHeightWhenAFoldCloses() {
        var fit = InlinePageFit()
        XCTAssertEqual(heights(&fit) { $0 + 40 }, [280])
        for _ in 0..<3 {
            XCTAssertEqual(heights(&fit, from: 280) { $0 + 140 }, [380])
            XCTAssertEqual(heights(&fit, from: 380) { $0 + 40 }, [280])
        }
    }

    func testPagePartlyFollowingItsFrameGetsTheHeightItFits() {
        var tall = InlinePageFit()
        XCTAssertEqual(heights(&tall) { $0 / 2 + 200 }, [320, 400])
        XCTAssertFalse(InlinePageLayout.sizing(for: tall, chatHeight: 800).scrollsInternally)
        var short = InlinePageFit()
        XCTAssertEqual(heights(&short) { $0 / 2 + 40 }, [160, 80])
    }

    func testPageThatGrowsWhileItsFrameDoesIsStillShownWhole() {
        for late in [330.0, 460] {
            var fit = InlinePageFit()
            _ = fit.take(.init(content: 300, width: 360, frame: 240))
            XCTAssertEqual(heights(&fit, from: 300) { _ in late }.last, late)
            XCTAssertFalse(InlinePageLayout.sizing(for: fit, chatHeight: 800).scrollsInternally)
        }
    }

    func testPageTallerInASmallerFrameRestsAtTheLargerOne() {
        var fit = InlinePageFit()
        XCTAssertEqual(heights(&fit) { $0 < 200 ? 260 : 150 }, [150, 260])
    }

    func testReadingOfAPageShownSmallerIsTakenInPoints() {
        typealias Sample = InlinePageFit.Sample
        XCTAssertEqual(Sample(reading: [980, 980, 490], viewWidth: 490), Sample(content: 490, width: 490, frame: 245))
        // A view 361.7 points wide reads 362: the same pixels.
        XCTAssertEqual(Sample(reading: [320, 362, 240], viewWidth: 361.7), Sample(content: 320, width: 361.7, frame: 240))
        XCTAssertNil(Sample(reading: [320, 0, 240], viewWidth: 362))
        XCTAssertNil(Sample(reading: [], viewWidth: 362))
    }

    func testUnusableReadingsAreIgnoredAndAnotherWidthStartsAgain() {
        var fit = InlinePageFit()
        XCTAssertFalse(fit.take(.init(content: .nan, width: 360, frame: 240)))
        XCTAssertFalse(fit.take(.init(content: 0, width: 360, frame: 240)))
        XCTAssertFalse(fit.take(.init(content: 300, width: 360, frame: 0)))
        XCTAssertNil(fit.height)

        _ = heights(&fit) { $0 + 40 }
        XCTAssertTrue(fit.take(.init(content: 200, width: 700, frame: 280)))
        XCTAssertEqual(fit.height, 200)
    }

    // MARK: - InlinePageLayout

    func testHeightClampBetweenMinAndSixtyPercentOfChatHeight() {
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 800), 480)
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 1000), 600)
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 0), InlinePageLayout.fallbackMaxHeight)
        XCTAssertEqual(InlinePageLayout.maxHeight(forChatHeight: 200), InlinePageLayout.leastMaxHeight)

        func sizing(_ content: Double) -> InlinePageLayout.Sizing {
            var fit = InlinePageFit()
            _ = fit.take(.init(content: content, width: 360, frame: 240))
            return InlinePageLayout.sizing(for: fit, chatHeight: 800)
        }

        // A page not measured yet has the default height without inner scroll.
        XCTAssertEqual(
            InlinePageLayout.sizing(for: InlinePageFit(), chatHeight: 800),
            .init(height: InlinePageLayout.defaultHeight, scrollsInternally: false)
        )

        // An almost empty page keeps minHeight and does not scroll internally.
        XCTAssertEqual(sizing(16), .init(height: InlinePageLayout.minHeight, scrollsInternally: false))

        // Medium page matches its content height without inner scroll.
        XCTAssertEqual(sizing(320.2), .init(height: 321, scrollsInternally: false))

        // Tall page caps at 60% of chat height and enables inner scrolling.
        XCTAssertEqual(sizing(900), .init(height: 480, scrollsInternally: true))

        // Sub-point jitter is ignored.
        XCTAssertFalse(InlinePageLayout.heightChangedSignificantly(from: 240, to: 240.4))
        XCTAssertTrue(InlinePageLayout.heightChangedSignificantly(from: 240, to: 241))
    }
}
