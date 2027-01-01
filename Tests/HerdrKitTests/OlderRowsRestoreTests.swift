import XCTest
@testable import HerdrKit

final class OlderRowsRestoreTests: XCTestCase {
    /// A small drag right after a jump: the rows above are drawn, then the drag's first sample ends
    /// the jump's navigation. A second block drawn before the first is put back moved the chat ten
    /// questions up.
    func testADragDuringARestoreKeepsItAndLetsNoSecondOneStart() throws {
        var restore = OlderRowsRestore()
        let claim = try XCTUnwrap(restore.claim(for: 4, navigation: 4, followUp: .revealOnly))
        XCTAssertEqual(restore.placement(for: claim, navigation: 4), .anchor)

        restore.readerInput(from: 4, to: 5)
        XCTAssertTrue(restore.isActive(navigation: 5))
        XCTAssertNil(restore.claim(for: 5, navigation: 5, followUp: .revealOnly))
        XCTAssertEqual(restore.placement(for: claim, navigation: 5), .shift)
        XCTAssertEqual(restore.release(claim, navigation: 5), .revealOnly)
        XCTAssertNotNil(restore.claim(for: 5, navigation: 5, followUp: .revealOnly))
    }

    /// A flick that reaches the top with no jump before it stays in the same navigation, and still
    /// carries a scroll to a row away.
    func testAFlickInTheSameNavigationShiftsInstead() throws {
        var restore = OlderRowsRestore()
        restore.readerInput(from: 2, to: 2)
        let claim = try XCTUnwrap(restore.claim(for: 2, navigation: 2, followUp: .none))
        XCTAssertEqual(restore.placement(for: claim, navigation: 2), .anchor, "input before it does not count")
        restore.readerInput(from: 2, to: 2)
        XCTAssertEqual(restore.placement(for: claim, navigation: 2), .shift)
        _ = restore.release(claim, navigation: 2)
        let next = try XCTUnwrap(restore.claim(for: 2, navigation: 2, followUp: .none))
        XCTAssertEqual(restore.placement(for: next, navigation: 2), .anchor)
    }

    func testAJumpOrSearchEndsARestoreForGood() throws {
        var restore = OlderRowsRestore()
        let old = try XCTUnwrap(restore.claim(for: 1, navigation: 1, followUp: .revealOnly))
        // A jump starts navigation 2; the reader's input in it does not revive the old restore.
        XCTAssertNil(restore.placement(for: old, navigation: 2))
        restore.readerInput(from: 2, to: 3)
        XCTAssertNil(restore.placement(for: old, navigation: 3))
        XCTAssertNil(restore.claim(for: 1, navigation: 3, followUp: .none), "a finished navigation claims nothing")

        // A newer restore is not the old one's to place or release.
        let new = try XCTUnwrap(restore.claim(for: 3, navigation: 3, followUp: .none))
        XCTAssertNil(restore.placement(for: old, navigation: 3))
        XCTAssertEqual(restore.release(old, navigation: 3), .none)
        XCTAssertEqual(restore.placement(for: new, navigation: 3), .anchor)

        restore.cancel()
        XCTAssertNil(restore.placement(for: new, navigation: 3))
        XCTAssertFalse(restore.isActive(navigation: 3))
    }

    func testWorkAskedForMeanwhileRunsOnceAfterwards() throws {
        var restore = OlderRowsRestore()
        let claim = try XCTUnwrap(restore.claim(for: 1, navigation: 1, followUp: .none))
        XCTAssertFalse(restore.hasFollowUp)
        restore.deferFetch(navigation: 1, retry: true)
        restore.deferFetch(navigation: 1, retry: false)
        XCTAssertNil(restore.claim(for: 1, navigation: 1, followUp: .revealOnly))
        restore.readerInput(from: 1, to: 2)
        XCTAssertTrue(restore.hasFollowUp)
        XCTAssertEqual(restore.release(claim, navigation: 2), .retryFetch)
        XCTAssertFalse(restore.hasFollowUp)
        XCTAssertEqual(restore.release(claim, navigation: 2), .none)
    }
}
