import Hammer
import UIKit
import XCTest
@testable import Herdr

/// In-process Hammer versions of selected `HerdrUITests/GuestShellTests` cases (`iphone-app`).
@MainActor
final class InAppGuestShellTests: InAppTestCase {

    /// In-process version of `HerdrUITests/GuestShellTests/testAcceptLandsOnGuestHome`.
    func testAcceptLandsOnGuestHome() async throws {
        try await launch(mock: "guestaccept")

        assertFound(await waitForLabel("Jerry shared llm-opt with you", timeout: 10),
                        "the accept screen should say who shared which agent")
        XCTAssertNotNil(node(label: "plotarmordev"), "the name the guest appears as should show")

        try await tap(try XCTUnwrap(button(id: "guest-accept")))

        let title = try require(await waitForID("guest-home-title", timeout: 10),
                                  "accepting should land on guest home")
        XCTAssertEqual(title.label, "Jerry's Mac Studio")
        assertFound(await waitForID("guest-agent-row", timeout: 10),
                        "guest home should list the shared agent")
    }

    /// In-process version of `HerdrUITests/GuestShellTests/testHomeShowsOnlyTheSharedAgentAndNoGram`.
    func testHomeShowsOnlyTheSharedAgentAndNoGram() async throws {
        try await launch(mock: "guest")

        let row = try require(await waitForID("guest-agent-row", timeout: 10),
                                "the shared agent's row should render")
        XCTAssertTrue((row.label ?? "").contains("llm-opt"),
                      "the row should be llm-opt, got \(row.label ?? "nil")")
        XCTAssertNotNil(node(label: "Shared by Jerry · 1 agent"))
        let rows = nodes { $0.identifier == "guest-agent-row" && $0.traits.contains(.button) }
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(nodes { $0.label?.contains("jarvis") == true }.isEmpty, "an agent that was not shared must not render")

        assertFound(await waitForLabel("Agents", traits: .button, timeout: 5))
        XCTAssertEqual(tabBarTitles(), ["Agents", "Settings"],
                       "without a shared Gram the tab bar holds only Agents and Settings")
        XCTAssertNotNil(button(label: "Settings"))
        XCTAssertNil(button(label: "Gram"), "no Gram tab where no owner shares Gram")
    }

    /// In-process version of `HerdrUITests/GuestShellTests/testLeaveRemovesTheShare`.
    func testLeaveRemovesTheShare() async throws {
        try await launch(mock: "guest")
        assertFound(await waitForID("guest-agent-row", timeout: 10))

        for _ in 0..<3 {
            guard let settingsTab = button(label: "Settings") else { break }
            if settingsTab.traits.contains(.selected) { break }
            try await tap(settingsTab)
            if await waitUntilTrue(timeout: 3, { self.button(label: "Settings")?.traits.contains(.selected) == true }) {
                break
            }
        }

        let card = try require(await waitForID("guest-settings-agent-card", timeout: 10),
                                 "guest Settings should lead with the share's card")
        try await tap(card)

        var leave = await waitForID("guest-leave", timeout: 10)
        for _ in 0..<4 where leave?.isHittable != true {
            try await hammer.fingerSwipe(direction: .up, distance: 300, duration: 0.3)
            leave = node(id: "guest-leave")
        }
        let hittableLeave = try XCTUnwrap(leave, "Shared with you should offer Leave share")
        let fingerprint = try XCTUnwrap(node(id: "guest-settings-fingerprint"))
        XCTAssertTrue((fingerprint.label ?? "").hasPrefix("SHA256:"),
                      "Settings should show this phone's key fingerprint")
        try await tap(hittableLeave)

        let confirm = try require(
            await waitForNode(timeout: 5) {
                $0.label == "Leave share" && $0.traits.contains(.button) && $0.identifier != "guest-leave"
            },
            "leaving should ask for confirmation")
        try await tap(confirm)

        assertHolds(await waitUntilGone(id: "guest-home-title", timeout: 5),
                      "leaving should close guest home")
        assertFound(await waitForID("connect-your-computer", timeout: 5),
                    "with no machines left the phone should be back on the first screen")
        XCTAssertNil(node(id: "shared-machine-row"), "the share should be gone")
    }
}
