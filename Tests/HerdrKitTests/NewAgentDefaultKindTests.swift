import XCTest
@testable import HerdrKit

final class NewAgentDefaultKindTests: XCTestCase {
    func testNothingChosenAndOmpInstalledPicksOmp() {
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["omp", "claude", "codex"], last: nil), "omp")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["claude", "codex", "omp"], last: nil), "omp")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["claude", "omp"], last: "gemini"), "omp")
    }

    func testLastChoiceWinsWhenStillOffered() {
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["omp", "claude", "codex"], last: "codex"), "codex")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["omp", "claude", "codex"], last: "claude"), "claude")
    }

    func testOmpNotInstalledMatchesPreviousBehavior() {
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["pi", "claude", "codex"], last: nil), "claude")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["claude", "codex", "gemini"], last: nil), "claude")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["pi", "codex"], last: nil), "pi")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: ["claude", "codex"], last: "gemini"), "claude")
        XCTAssertEqual(NewAgentDefaultKind.pick(offered: [], last: "codex"), "claude")
    }
}
