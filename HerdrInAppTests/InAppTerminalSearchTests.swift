import Hammer
import UIKit
import XCTest
@testable import Herdr

/// In-process Hammer versions of selected `HerdrUITests/TerminalSearchTests` cases (`iphone-terminal`).
@MainActor
final class InAppTerminalSearchTests: InAppTestCase {

    private func launchResize(environment: [String: String] = [:]) async throws {
        try await launch(mock: "resize", environment: environment)
        assertFound(await waitForID("terminal-interaction-probe", timeout: 15))
        let ready = await waitUntilTrue(timeout: 15) {
            let p = self.probe()
            return (p["opens"] as? Int) == 1
                && (p["requests"] as? Int ?? 0) > 0
                && (p["covered"] as? Bool) == false
                && p["top"] != nil
        }
        XCTAssertTrue(ready, "Last painted receipt: \(probe())")
    }

    private func probe() -> [String: Any] {
        guard let label = node(id: "terminal-interaction-probe")?.label else { return [:] }
        return (try? JSONSerialization.jsonObject(with: Data(label.utf8))) as? [String: Any] ?? [:]
    }

    private func headerButton(_ id: String) async throws -> ElementSnapshot {
        let found = await waitForNode(timeout: 10) { $0.identifier == id && $0.isHittable }
        return try XCTUnwrap(found, "no hittable \(id) in the header")
    }

    private func openFind() async throws -> ElementSnapshot {
        try await tap(try await headerButton("terminal-find"))
        let field = await waitForNode(timeout: 5) { $0.identifier == "terminal-find-field" && $0.isHittable }
        return try XCTUnwrap(field, "tapping the magnifier must reveal the field")
    }

    private func findCount() async -> ElementSnapshot? {
        await waitForNode(timeout: 5) { $0.identifier == "terminal-find-count" && $0.isVisible }
    }

    /// In-process version of `HerdrUITests/TerminalSearchTests/testFindRevealsAMatchInHistory`.
    func testFindRevealsAMatchInHistory() async throws {
        try await launchResize()
        let field = try await openFind()
        try await tap(field)
        try await type("ANCHOR020")

        let count = try require(await findCount())
        XCTAssertNotEqual(count.label, "none", "the seeded anchor must be findable")

        let revealed = await waitUntilTrue(timeout: 15) {
            let p = self.probe()
            guard let row = p["markerRow"] as? Int, let rows = p["rows"] as? Int else { return false }
            return row >= 0 && row < rows
        }
        XCTAssertTrue(revealed, "ANCHOR020 must be revealed in the viewport; probe: \(probe())")
    }

    /// In-process version of `HerdrUITests/TerminalSearchTests/testMissingTermReportsNone`.
    func testMissingTermReportsNone() async throws {
        try await launchResize()
        let field = try await openFind()
        try await tap(field)
        try await type("zzz-not-in-this-buffer")

        let matched = await waitUntilTrue(timeout: 5) {
            self.node(id: "terminal-find-count")?.label == "none"
        }
        XCTAssertTrue(matched, "missing term must report none; got \(node(id: "terminal-find-count")?.label ?? "nil")")
    }

    /// In-process version of `HerdrUITests/TerminalSearchTests/testClosingSearchKeepsThePosition`.
    func testClosingSearchKeepsThePosition() async throws {
        try await launchResize()
        let field = try await openFind()
        try await tap(field)
        try await type("ANCHOR020")

        let revealed = await waitUntilTrue(timeout: 15) {
            let p = self.probe()
            guard let row = p["markerRow"] as? Int, let rows = p["rows"] as? Int else { return false }
            return row >= 0 && row < rows
        }
        XCTAssertTrue(revealed, "ANCHOR020 must be revealed before closing find")
        let atMatch = probe()["top"] as? String

        try await tap(try await headerButton("terminal-find"))
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(id: "terminal-find-field")?.isHittable != true })
        XCTAssertEqual(probe()["top"] as? String, atMatch,
                       "closing the find bar must not jump back to the newest output")
    }

    /// The counter shows another match. A counter that went away has not moved.
    private func counterMoves(from label: String) async -> Bool {
        await waitUntilTrue(timeout: 5) {
            self.node(id: "terminal-find-count")?.label.map { $0 != label } ?? false
        }
    }

    /// In-process version of `HerdrUITests/TerminalSearchTests/testNextAndPreviousStepBetweenMatches`.
    func testNextAndPreviousStepBetweenMatches() async throws {
        try await launchResize()
        let field = try await openFind()
        try await tap(field)
        try await type("RECORD")

        let count = try require(await findCount())
        XCTAssertNotEqual(count.label, "none")

        let first = try XCTUnwrap(count.label)
        try await tap(try await headerButton("terminal-find-next"))
        assertHolds(await counterMoves(from: first),
                      "next must move to another match")

        let second = try XCTUnwrap(node(id: "terminal-find-count")?.label)
        try await tap(try await headerButton("terminal-find-previous"))
        assertHolds(await counterMoves(from: second),
                      "previous must move back")
    }

    /// A tap on the reply field right after one on the terminal keeps the focus: the terminal's
    /// delayed single tap used to take it back, and the draft was typed into the agent (#1593).
    /// In-process because XCUITest waits for the app to idle between two taps, which outlasts
    /// the double-tap window.
    func testReplyFieldKeepsFocusRightAfterATerminalTap() async throws {
        try await launchResize()
        let terminal = try require(await waitForNode {
            $0.element.object is LiveTerminalView.ReadOnlyTerminalView && $0.isHittable
        })
        let reply = try require(await waitForNode { $0.identifier == "terminal-reply-input" && $0.isHittable })
        let sent = probe()["input"] as? String

        try await hammer.fingerTap(at: CGPoint(x: terminal.frame.midX, y: terminal.frame.midY))
        let firstTap = CACurrentMediaTime()
        try await hammer.fingerTap(at: CGPoint(x: reply.frame.midX, y: reply.frame.midY))
        try XCTSkipIf(CACurrentMediaTime() - firstTap > 0.3, "too slow to tap twice in the double-tap window")
        // Past the double-tap window, where the delayed tap acts.
        try await hammer.wait(1)
        try await type("draft")

        let typed = await waitUntilTrue(timeout: 5) { self.node(id: "terminal-reply-input")?.value == "draft" }
        XCTAssertTrue(typed, "the reply field lost the focus. Receipt: \(probe())")
        XCTAssertEqual(probe()["input"] as? String, sent, "the draft went to the terminal")
    }
}
