import Foundation
import XCTest
@testable import HerdrKit

final class ActivityWordsTests: XCTestCase {
    private struct TableFile: Decodable {
        let version: Int
        let maxParts: Int
        let moreLabel: String
        let thinkingLabel: String
        let thinkingLiveLabel: String
        let workingLiveLabel: String
        let failedOne: String
        let failedMany: String
        let mcpPrefixes: [String]
        let shellCommandPrefixes: [String]
        let groups: [GroupItem]
        let cases: [CaseItem]
    }

    private struct GroupItem: Decodable {
        let id: String
        let one: String
        let many: String
        let live: String
        let tools: [String]
    }

    private struct StepItem: Decodable {
        let tool: String?
        let status: String?
        let error: String?
        let intent: String?
    }

    private struct CaseItem: Decodable {
        let name: String
        let steps: [StepItem]?
        let hasThoughts: Bool?
        let expect: String?
        let liveTool: String?
        let liveIntent: String?
        let liveDetail: String?
        let expectLive: String?
    }

    private func fixtureURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HerdrKitTests
            .appendingPathComponent("Fixtures/activity-words.json")
    }

    private func loadFixture() throws -> TableFile {
        let data = try Data(contentsOf: fixtureURL())
        return try JSONDecoder().decode(TableFile.self, from: data)
    }

    func testTableMatchesSharedFixture() throws {
        let table = try loadFixture()
        XCTAssertEqual(ActivityWords.maxParts, table.maxParts)
        XCTAssertEqual(ActivityWords.moreLabel, table.moreLabel)
        XCTAssertEqual(ActivityWords.thinkingLabel, table.thinkingLabel)
        XCTAssertEqual(ActivityWords.thinkingLiveLabel, table.thinkingLiveLabel)
        XCTAssertEqual(ActivityWords.workingLiveLabel, table.workingLiveLabel)
        XCTAssertEqual(ActivityWords.failedOne, table.failedOne)
        XCTAssertEqual(ActivityWords.failedMany, table.failedMany)
        XCTAssertEqual(ActivityWords.mcpPrefixes, table.mcpPrefixes)
        XCTAssertEqual(ActivityWords.shellCommandPrefixes, Set(table.shellCommandPrefixes))
        XCTAssertEqual(ActivityWords.groups.count, table.groups.count)

        for (swiftGroup, jsonGroup) in zip(ActivityWords.groups, table.groups) {
            XCTAssertEqual(swiftGroup.id, jsonGroup.id)
            XCTAssertEqual(swiftGroup.one, jsonGroup.one)
            XCTAssertEqual(swiftGroup.many, jsonGroup.many)
            XCTAssertEqual(swiftGroup.live, jsonGroup.live)
            XCTAssertEqual(swiftGroup.tools, jsonGroup.tools)
        }
    }

    func testSharedCasesFromFixture() throws {
        let table = try loadFixture()
        XCTAssertGreaterThanOrEqual(table.cases.count, 30, "expected full shared activity-words suite")

        for item in table.cases {
            if let expected = item.expect {
                let inputs = (item.steps ?? []).map {
                    ActivityStepInput(tool: $0.tool, status: $0.status, error: $0.error, intent: $0.intent)
                }
                let result = ActivityWords.summarize(steps: inputs, hasThoughts: item.hasThoughts ?? false)
                XCTAssertEqual(result.text, expected, "case '\(item.name)'")
            }
            if let expectedLive = item.expectLive {
                let got = ActivityWords.liveStepLabel(
                    tool: item.liveTool,
                    hasThoughts: item.hasThoughts ?? false,
                    intent: item.liveIntent,
                    detail: item.liveDetail
                )
                XCTAssertEqual(got, expectedLive, "live case '\(item.name)'")
            }
        }
    }

    func testTranscriptWorkSummaryAndLiveLabel() {
        let entries: [TranscriptEntry] = [
            TranscriptEntry(id: "u1", tsMs: 1_000, kind: .user(text: "Check stock", author: .owner)),
            TranscriptEntry(id: "t1", tsMs: 1_100, kind: .thinking(text: "Checking inventory")),
            TranscriptEntry(id: "s1", tsMs: 1_200, kind: .step(TranscriptStep(
                tool: "read", intent: "Reading stock.csv", status: .ok))),
            TranscriptEntry(id: "s2", tsMs: 1_300, kind: .step(TranscriptStep(
                tool: "bash", intent: "Run supplier check", status: .error, detail: "exit 1"))),
            TranscriptEntry(id: "s3", tsMs: 1_400, kind: .step(TranscriptStep(
                tool: "bash", intent: "Retry supplier check", status: .running, detail: "python3 scripts/sync.py"))),
        ]
        let turns = TranscriptGrouping.turns(entries, working: true)
        guard case .work(let work)? = turns.first?.items.first else {
            return XCTFail("expected a work item")
        }
        XCTAssertTrue(work.live)
        XCTAssertEqual(ActivityWords.summarize(work), ActivityWorkSummary(
            text: "Read a file, ran 2 commands · 1 failed",
            failedCount: 1
        ))
        XCTAssertEqual(ActivityWords.liveLabel(for: work), "Retry supplier check · 1 failed")
    }

    func testShouldHideWorkingFooterPreventsDuplicateLiveStep() {
        let entries: [TranscriptEntry] = [
            TranscriptEntry(id: "u1", tsMs: 1_000, kind: .user(text: "Sync", author: .owner)),
            TranscriptEntry(id: "s1", tsMs: 1_200, kind: .step(TranscriptStep(
                tool: "bash", intent: "Run supplier stock check", status: .running))),
        ]
        let turns = TranscriptGrouping.turns(entries, working: true)
        guard case .work(let liveWork)? = turns.first?.items.first else {
            return XCTFail("expected live work")
        }

        // Simple view hides the footer whenever the last row is already the live work row.
        XCTAssertTrue(ActivityWords.shouldHideWorkingFooter(
            lastWork: liveWork, live: true, showDetails: false, workingIntent: "Something else"))

        // Detailed view hides the footer only when both show the same running step intent.
        XCTAssertTrue(ActivityWords.shouldHideWorkingFooter(
            lastWork: liveWork, live: true, showDetails: true, workingIntent: "Run supplier stock check"))
        XCTAssertFalse(ActivityWords.shouldHideWorkingFooter(
            lastWork: liveWork, live: true, showDetails: true, workingIntent: "Different step"))

        // Trailing rows or non-live chat keep the footer logic from suppressing.
        XCTAssertFalse(ActivityWords.shouldHideWorkingFooter(
            lastWork: liveWork, live: true, showDetails: false, workingIntent: "Run supplier stock check",
            hasTrailingRows: true))
        XCTAssertFalse(ActivityWords.shouldHideWorkingFooter(
            lastWork: liveWork, live: false, showDetails: false, workingIntent: "Run supplier stock check"))
        XCTAssertFalse(ActivityWords.shouldHideWorkingFooter(
            lastWork: nil, live: true, showDetails: false, workingIntent: "Run supplier stock check"))
    }

    func testThoughtsOnlyTransitionsBetweenThinkingAndThought() {
        let entries: [TranscriptEntry] = [
            TranscriptEntry(id: "u1", tsMs: 1_000, kind: .user(text: "Check ledger", author: .owner)),
            TranscriptEntry(id: "t1", tsMs: 1_100, kind: .thinking(text: "Reviewing entries")),
        ]
        let turns = TranscriptGrouping.turns(entries, working: true)
        guard case .work(let work)? = turns.first?.items.first else {
            return XCTFail("expected a thoughts-only work item")
        }
        XCTAssertTrue(work.steps.isEmpty)
        XCTAssertEqual(ActivityWords.liveLabel(for: work), "Thinking")
        XCTAssertEqual(ActivityWords.summarize(work).text, "Thought")
    }

    func testLiveLabelFallsBackToWorkingSnapshotWhenNoStepIsRunning() {
        let entries: [TranscriptEntry] = [
            TranscriptEntry(id: "u1", tsMs: 1_000, kind: .user(text: "Check sales", author: .owner)),
            TranscriptEntry(id: "s1", tsMs: 1_100, kind: .step(TranscriptStep(
                tool: "read", intent: "Reading sales", status: .ok))),
        ]
        let turns = TranscriptGrouping.turns(entries, working: true)
        guard case .work(let work)? = turns.first?.items.first else {
            return XCTFail("expected a work item")
        }
        let plainWorking = TranscriptWorking(intent: "Checking December sales", tool: "", sinceMs: 1_200)
        XCTAssertEqual(ActivityWords.liveLabel(for: work, working: plainWorking), "Checking December sales")

        let rawWorking = TranscriptWorking(intent: "bun test", tool: "bash", sinceMs: 1_200)
        XCTAssertEqual(ActivityWords.liveLabel(for: work, working: rawWorking), "Running a command")
    }

    func testLiveLabelRejectsRawCommandMatchingStepDetailAndAllowsPlainSentences() {
        let rawEntries: [TranscriptEntry] = [
            TranscriptEntry(id: "u1", tsMs: 1_000, kind: .user(text: "Check service", author: .owner)),
            TranscriptEntry(id: "s1", tsMs: 1_100, kind: .step(TranscriptStep(
                tool: "bash", intent: "systemctl status nginx", status: .running, detail: "systemctl status nginx"))),
        ]
        let rawTurns = TranscriptGrouping.turns(rawEntries, working: true)
        guard case .work(let rawWork)? = rawTurns.first?.items.first else {
            return XCTFail("expected a work item")
        }
        XCTAssertEqual(ActivityWords.liveLabel(for: rawWork), "Running a command")

        XCTAssertEqual(
            ActivityWords.liveStepLabel(tool: "bash", intent: "systemctl status", detail: "systemctl status nginx"),
            "Running a command"
        )
        XCTAssertEqual(
            ActivityWords.liveStepLabel(tool: "bash", intent: "uptime pretty", detail: "uptime"),
            "Running a command"
        )
        XCTAssertEqual(
            ActivityWords.liveStepLabel(tool: "bash", intent: "find the slow query", detail: "rg slow_query src/"),
            "find the slow query"
        )
        XCTAssertEqual(
            ActivityWords.liveStepLabel(tool: "edit", intent: "make the header smaller", detail: "src/header.css"),
            "make the header smaller"
        )
    }
}
