import XCTest
@testable import HerdrKit

final class PlanTopicsTests: XCTestCase {
    private func task(_ phase: String?, _ status: TranscriptTaskStatus) -> TranscriptPlanItem {
        TranscriptPlanItem(text: "x", done: status == .completed, status: status, phase: phase)
    }

    func testTopicsKeepTheirOrderAndTheOneInProgressIsCurrent() {
        let topics = PlanTopics.topics([
            task("Build", .completed), task("Ship", .pending), task("Build ", .pending), task("Ship", .inProgress),
            task(nil, .blocked),
        ])
        XCTAssertEqual(topics.map(\.name), ["Build", "Ship", ""])
        XCTAssertEqual(topics.map(\.left), [[2], [1, 3], [4]])
        XCTAssertEqual(topics.map(\.done), [[0], [], []])
        XCTAssertEqual(topics.map(\.current), [false, true, false])
        XCTAssertEqual(topics[0].share, 0.5)
    }

    func testCurrentIsTheNextTopicWhenNothingIsInProgressAndNoneWhenAllIsDone() {
        XCTAssertEqual(PlanTopics.topics([task("A", .completed), task("B", .pending)]).map(\.current), [false, true])
        XCTAssertEqual(PlanTopics.topics([task("A", .completed)]).map(\.current), [false])
        XCTAssertTrue(PlanTopics.topics([]).isEmpty)
    }

    /// Topics that take turns: the open one holds the task the status line names, not the first topic.
    func testCurrentHoldsTheTaskTheStatusLineNames() {
        for status in [TranscriptTaskStatus.inProgress, .pending] {
            let items = [task("A", .completed), task("B", status), task("A", status)]
            XCTAssertEqual(PlanTopics.next(items), 1)
            XCTAssertEqual(PlanTopics.topics(items).map(\.current), [false, true])
        }
    }

    func testWhatTheReaderOpenedOrClosedStays() {
        var expanded: Set<String> = []
        XCTAssertTrue(PlanTopics.isOpen("topic/A", usually: true, in: expanded))
        XCTAssertFalse(PlanTopics.isOpen("topic/A", in: expanded))
        PlanTopics.setOpen(true, "topic/A", in: &expanded)
        XCTAssertTrue(PlanTopics.isOpen("topic/A", in: expanded), "open also once the agent has moved on")
        PlanTopics.setOpen(false, "topic/A", in: &expanded)
        XCTAssertFalse(PlanTopics.isOpen("topic/A", usually: true, in: expanded))
    }
}
