import XCTest
@testable import HerdrKit

final class GramFeedWindowTests: XCTestCase {
    func testFollowedCapIsTwiceWindowWithPositiveFloor() {
        XCTAssertEqual(GramFeedWindow.followedCap(window: 80), 160)
        XCTAssertEqual(GramFeedWindow.followedCap(window: 6), 12)
        XCTAssertEqual(GramFeedWindow.followedCap(window: 20), 40)
        XCTAssertEqual(GramFeedWindow.followedCap(window: 1), 2)
        XCTAssertEqual(GramFeedWindow.followedCap(window: 0), 2)
        XCTAssertEqual(GramFeedWindow.followedCap(window: -10), 2)
    }

    func testTrimmedLimitPreservesWindowBelowAndAtCap() {
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 80, window: 80, atBottom: true, isSearching: false),
            80
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 120, window: 80, atBottom: true, isSearching: false),
            120
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 160, window: 80, atBottom: true, isSearching: false),
            160,
            "at the exact followed cap (2 * window), keep the window"
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 40, window: 80, atBottom: true, isSearching: false),
            40,
            "never grows a limit that is already smaller than the window"
        )
    }

    func testTrimmedLimitSlidesBackAboveCapWhenAtBottomAndNotSearching() {
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 161, window: 80, atBottom: true, isSearching: false),
            80
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 320, window: 80, atBottom: true, isSearching: false),
            80
        )
        // Custom HERDR_GRAM_RENDER_WINDOW overrides (e.g. UI test windows of 6 or 20).
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 12, window: 6, atBottom: true, isSearching: false),
            12
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 13, window: 6, atBottom: true, isSearching: false),
            6
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 41, window: 20, atBottom: true, isSearching: false),
            20
        )
    }

    func testTrimmedLimitPreservesExpandedWindowWhenScrolledUpOrSearching() {
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 320, window: 80, atBottom: false, isSearching: false),
            320,
            "scrolled up in history must not discard older rows"
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 320, window: 80, atBottom: true, isSearching: true),
            320,
            "active search results must not be trimmed at the bottom"
        )
        XCTAssertEqual(
            GramFeedWindow.trimmedLimit(current: 320, window: 80, atBottom: false, isSearching: true),
            320
        )
    }

    func testBackgroundLimitResetsExpandedWindowUnlessSearching() {
        XCTAssertEqual(
            GramFeedWindow.backgroundLimit(current: 80, window: 80, isSearching: false),
            80
        )
        XCTAssertEqual(
            GramFeedWindow.backgroundLimit(current: 50, window: 80, isSearching: false),
            50,
            "does not grow a limit below window"
        )
        XCTAssertEqual(
            GramFeedWindow.backgroundLimit(current: 81, window: 80, isSearching: false),
            80
        )
        XCTAssertEqual(
            GramFeedWindow.backgroundLimit(current: 400, window: 80, isSearching: false),
            80
        )
        XCTAssertEqual(
            GramFeedWindow.backgroundLimit(current: 400, window: 80, isSearching: true),
            400,
            "active search keeps its loaded match window across backgrounding"
        )
        // Custom HERDR_GRAM_RENDER_WINDOW override.
        XCTAssertEqual(
            GramFeedWindow.backgroundLimit(current: 18, window: 6, isSearching: false),
            6
        )
    }
}
