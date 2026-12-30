@testable import HerdrKit
import XCTest

/// `ComposerLoadLine`: a drop that arrives while a slow paste or photo is still loading
/// waits for it, and Send stays held until both are in the draft. Each load stays open
/// until the test ends it, so the order is observed rather than raced.
@MainActor
final class ComposerLoadLineTests: XCTestCase {
    private let line = ComposerLoadLine()
    private var draft: [String] = []
    private var open: [String: CheckedContinuation<Void, Never>] = [:]

    private func add(_ name: String) {
        line.add { [unowned self] in
            await withCheckedContinuation { open[name] = $0 }
            draft.append(name)
        }
    }

    /// Runs the main actor until `condition` holds, checking that Send stays held meanwhile.
    private func waitWhileLoading(until condition: () -> Bool, line number: UInt = #line) async {
        for _ in 0..<1_000 where !condition() {
            XCTAssertTrue(line.isLoading, "Send opened with a load pending", line: number)
            await Task.yield()
        }
        XCTAssertTrue(condition(), "the next load never ran", line: number)
    }

    func testADropWaitsForASlowPasteAndSendStaysHeldUntilBothLand() async throws {
        XCTAssertFalse(line.isLoading)
        add("paste")
        add("drop")
        add("second drop")
        XCTAssertTrue(line.isLoading, "Send is held from the moment a load is added")

        await waitWhileLoading { open["paste"] != nil }
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(Array(open.keys), ["paste"], "a drop ran beside the paste it should wait for")

        open.removeValue(forKey: "paste")?.resume()
        await waitWhileLoading { open["drop"] != nil }
        XCTAssertEqual(draft, ["paste"])

        open.removeValue(forKey: "drop")?.resume()
        await waitWhileLoading { open["second drop"] != nil }
        XCTAssertEqual(draft, ["paste", "drop"])

        open.removeValue(forKey: "second drop")?.resume()
        await waitWhileLoading { draft.count == 3 }
        for _ in 0..<100 where line.isLoading { await Task.yield() }
        XCTAssertFalse(line.isLoading)
        XCTAssertEqual(draft, ["paste", "drop", "second drop"])
    }
}
