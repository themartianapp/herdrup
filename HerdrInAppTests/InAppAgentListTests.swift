import Hammer
import UIKit
import XCTest
@testable import Herdr

/// In-process Hammer versions of selected `HerdrUITests` agent-list tests (`iphone-app`:
/// `AgentListChromeTests`, `ArchivedCloseTests`, `SessionPillsTests`).
@MainActor
final class InAppAgentListTests: InAppTestCase {

    /// In-process version of `HerdrUITests/AgentListChromeTests/testSearchFiltersAndClears`.
    func testSearchFiltersAndClears() async throws {
        try await launch(mock: "list")

        let toggle = try require(await waitForID("agent-search-toggle", timeout: 10),
                                   "floating top bar should offer search toggle")
        XCTAssertTrue(toggle.isHittable)
        XCTAssertNil(node(id: "agent-search"), "agent search starts collapsed")

        try await tap(toggle)
        let search = try require(await waitForID("agent-search", timeout: 5),
                                   "tapping search toggle should reveal agent-search")
        XCTAssertNil(button(label: "Clear search"), "nothing to clear yet")

        try await tap(search)
        try await type("jarvis")
        assertFound(await waitForLabel("jarvis", timeout: 3))
        assertHolds(await waitUntilGone(label: "vetrina", timeout: 3))

        try await tap(try require(await waitForLabel("Clear search", traits: .button, timeout: 3)))
        assertFound(await waitForLabel("vetrina", timeout: 5))
        XCTAssertNil(button(label: "Clear search"))
        XCTAssertNotNil(node(id: "agent-search"), "clearing search text keeps the field open")

        try await tap(try XCTUnwrap(node(id: "agent-search")))
        try await type("jarvis")
        assertHolds(await waitUntilGone(label: "vetrina", timeout: 3))
        try await tap(try XCTUnwrap(button(id: "agent-search-toggle")))
        assertHolds(await waitUntilGone(id: "agent-search", timeout: 5),
                      "tapping search toggle again should collapse the field")
        assertFound(await waitForLabel("vetrina", timeout: 5),
                        "closing search should clear the filter and restore the roster")
    }

    /// In-process version of `HerdrUITests/ArchivedCloseTests/testCloseAsksBeforeRemovingAnArchivedAgent`.
    func testCloseAsksBeforeRemovingAnArchivedAgent() async throws {
        try await launch(mock: "archivedClose", environment: ["HERDR_REDRAW_ON_TOUCH": "1"])

        let archived = try require(await waitForLabel("Archived, 1", traits: .button, timeout: 12),
                                     "the Archived row should be listed")
        try await tap(archived)
        let row = try require(await waitForLabel("huurjacht", timeout: 6),
                                "opening Archived should show its agent")
        try await hammer.fingerLongPress(at: row.element, duration: 1.0)
        assertFound(await waitForLabel("Unarchive", traits: .button, timeout: 6),
                        "the row's menu should open")

        let close = try XCTUnwrap(button(label: "Close"),
                                  "a daemon with agent.forget should offer Close")
        try await tap(close)

        assertFound(await waitForLabel("Close huurjacht?", timeout: 6),
                        "Close should ask for confirmation, naming the agent")
        XCTAssertNotNil(node(label: "It leaves the Archived list. Its transcript stays on the machine."))
        let bounds = hammer.window.bounds
        try await hammer.fingerTap(at: CGPoint(x: bounds.midX, y: bounds.height * 0.12))
        assertHolds(await waitUntilGone(label: "Close huurjacht?", timeout: 6),
                      "tapping outside should dismiss the confirmation")
        XCTAssertNotNil(node(label: "huurjacht"), "cancelling must leave the archived agent listed")
    }

    /// In-process version of `HerdrUITests/SessionPillsTests/testSwitchingShowsTheNewSessionsAgentsWithoutWaitingForItsLoad`.
    func testSwitchingShowsTheNewSessionsAgentsWithoutWaitingForItsLoad() async throws {
        try await launch(mock: "sessions")

        assertFound(await waitForLabel("mcb-air/mcb-air", timeout: 12),
                        "the roster should have loaded")
        let personal = try require(await waitForLabel("personal, 3 need you", traits: .button, timeout: 6),
                                     "the pills should have checked the other sessions")
        try await tap(personal)

        let selectedPersonal = await waitForNode(timeout: 1.5) {
            $0.label == "personal, 3 need you" && $0.traits.contains(.button) && $0.traits.contains(.selected)
        }
        XCTAssertNotNil(selectedPersonal, "the tapped session should be the current one")
        assertFound(await waitForLabel("mcb-air/mcb-air", timeout: 1.5),
                        "the new session's agents should show at once, not after its 4 s load")
    }
}
