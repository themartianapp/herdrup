import XCTest
@testable import HerdrKit

/// `GramMentionHighlight`: the @-mention list's keyboard highlight follows the agent, not the row.
final class GramMentionHighlightTests: XCTestCase {
    private let localScout = GramRecipient(from: "scout", name: "scout", machine: "studio")
    private let remoteScout = GramRecipient(from: "pi/scout", name: "scout", machine: "pi")
    private let builder = GramRecipient(from: "builder", name: "builder", machine: nil)

    /// #964 review P1: the remote scout is highlighted, then a Gram from the local scout moves
    /// it to the top. Return still picks the remote scout the owner chose, not whoever now
    /// holds that row.
    func testAReorderKeepsTheHighlightedAgent() {
        var highlight = GramMentionHighlight()
        let before = [localScout, remoteScout, builder]
        highlight.reset(to: before)
        highlight.move(1, in: before)
        XCTAssertEqual(highlight.pick(in: before), remoteScout)

        let after = [remoteScout, localScout, builder]
        XCTAssertEqual(highlight.index(in: after), 0)
        XCTAssertEqual(highlight.pick(in: after), remoteScout)
    }

    /// The highlighted agent left the list: Return picks nobody until the owner chooses again,
    /// also once it is back (#964 r2 review P2).
    func testALeftAgentIsNotReplacedByItsRowsNewHolder() {
        var highlight = GramMentionHighlight()
        let before = [localScout, remoteScout]
        highlight.reset(to: before)
        highlight.move(1, in: before)

        let after = [localScout, builder]
        highlight.keep(in: after)
        XCTAssertNil(highlight.pick(in: after))
        highlight.keep(in: before)
        XCTAssertNil(highlight.pick(in: before), "the agent came back without being chosen again")
        highlight.move(1, in: after)
        XCTAssertEqual(highlight.pick(in: after), localScout)
    }

    func testUpAndDownWrap() {
        var highlight = GramMentionHighlight()
        let agents = [localScout, remoteScout, builder]
        highlight.reset(to: agents)
        highlight.move(-1, in: agents)
        XCTAssertEqual(highlight.pick(in: agents), builder)
        highlight.move(1, in: agents)
        XCTAssertEqual(highlight.pick(in: agents), localScout)
        highlight.reset(to: [])
        XCTAssertNil(highlight.pick(in: agents))
        highlight.move(-1, in: agents)
        XCTAssertEqual(highlight.pick(in: agents), builder)
    }
}
