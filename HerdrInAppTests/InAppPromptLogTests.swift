import Hammer
import UIKit
import XCTest
@testable import Herdr

/// In-process Hammer versions of `HerdrUITests/PromptLogTests` (`iphone-terminal`).
@MainActor
final class InAppPromptLogTests: InAppTestCase {

    /// In-process version of `HerdrUITests/PromptLogTests/testPromptLogSheetShowsSectionsAndExpandsEarlier`.
    func testPromptLogSheetShowsSectionsAndExpandsEarlier() async throws {
        try await launch(mock: "promptlog")

        let clockButton = try require(await waitForID("prompt-log-button", timeout: 12),
                                        "clock button should appear when prompt_log capability is advertised")
        try await tap(clockButton)

        assertFound(await waitForLabel("Waiting on agents", timeout: 6),
                        "prompt history sheet should show Waiting on agents header")
        XCTAssertTrue(node(id: "prompt-log-section-needs-you") != nil || node(label: "Needs you, 1") != nil,
                      "Needs you section should appear")
        XCTAssertTrue(node(id: "prompt-log-section-working") != nil || node(label: "Working, 2") != nil,
                      "Working section should appear")
        XCTAssertTrue(node(id: "prompt-log-section-new-replies") != nil || node(label: "New replies, 1") != nil,
                      "New replies section should appear")

        assertFound(await waitForID("prompt-log-row-pl-queue-1", timeout: 4),
                        "queued prompt row should be visible")

        let earlier = try require(await waitForID("prompt-log-earlier", timeout: 4),
                                    "Earlier disclosure row should exist")
        XCTAssertNil(node(id: "prompt-log-row-pl-earlier-1"), "earlier rows should start folded")
        try await tap(earlier)
        assertFound(await waitForID("prompt-log-row-pl-earlier-1", timeout: 4),
                        "tapping Earlier should expand read replies")

        let markAllRead = try require(await waitForID("prompt-log-mark-all-read", timeout: 4),
                                        "Mark all read should show while unread replies exist")
        try await tap(markAllRead)
        assertHolds(await waitUntilGone(id: "prompt-log-mark-all-read", timeout: 4),
                      "Mark all read should disappear once all replies are read")
    }

    /// In-process version of `HerdrUITests/PromptLogTests/testAPromptOnAStoppedPaneSaysUnavailable`.
    func testAPromptOnAStoppedPaneSaysUnavailable() async throws {
        try await launch(mock: "promptlog")

        let clockButton = try require(await waitForID("prompt-log-button", timeout: 12),
                                        "clock button should appear when prompt_log capability is advertised")
        try await tap(clockButton)

        let earlier = try require(await waitForID("prompt-log-earlier", timeout: 6),
                                    "Earlier disclosure row should exist")
        try await tap(earlier)

        var row = await waitForID("prompt-log-row-pl-stopped-1", timeout: 1)
        for _ in 0..<5 where row == nil {
            if let scroll = node(id: "prompt-log-scroll") {
                try await hammer.fingerSwipe(at: scroll.frame, direction: .up, distance: 260, duration: 0.4)
            } else {
                try await hammer.fingerSwipe(direction: .up, distance: 260, duration: 0.4)
            }
            row = await waitForID("prompt-log-row-pl-stopped-1", timeout: 1)
        }
        let stoppedRow = try XCTUnwrap(row, "the stopped pane's prompt should be listed under Earlier")
        XCTAssertTrue((stoppedRow.label ?? "").contains("trend-scout · Unavailable"),
                      "a prompt on a pane missing from the live census says Unavailable; label: \(stoppedRow.label ?? "nil")")
    }
}
