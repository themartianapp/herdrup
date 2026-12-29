import XCTest
@testable import HerdrKit

final class JobTimelineTests: XCTestCase {
    private let minMs: UInt64 = 60_000
    private let command = "/usr/local/bin/fleet-job auto --spare 300s -- bun test"

    private func start(
        _ id: String,
        at minutes: UInt64,
        intent: String = "Running all tests",
        command: String? = nil
    ) -> TranscriptEntry {
        let cmd = command ?? self.command
        return TranscriptEntry(
            id: id,
            tsMs: minutes * minMs,
            kind: .step(TranscriptStep(
                tool: "bash",
                intent: intent,
                status: .ok,
                detail: "cd /work\n\(cmd) --all\necho done"
            ))
        )
    }

    private func report(
        _ id: String,
        at minutes: UInt64,
        body: String,
        label: String = "fleet-job-7",
        command: String? = nil
    ) -> TranscriptEntry {
        let cmd = command ?? self.command
        return TranscriptEntry(
            id: id,
            tsMs: minutes * minMs,
            kind: .note(TranscriptNote(
                source: .other,
                title: "Background job \(label) (( \(cmd)…",
                body: body
            ))
        )
    }

    private func end(
        _ id: String,
        at minutes: UInt64,
        status: String = "completed",
        label: String = "fleet-job-7"
    ) -> TranscriptEntry {
        TranscriptEntry(
            id: id,
            tsMs: minutes * minMs,
            kind: .note(TranscriptNote(
                source: .asyncResult,
                title: "Background job \(label) (( \(command)…",
                body: "Resume your work using the result below.\nall output",
                jobStatuses: [status]
            ))
        )
    }

    private func waitStep(_ id: String, at minutes: UInt64, status: TranscriptStepStatus = .ok) -> TranscriptEntry {
        TranscriptEntry(
            id: id,
            tsMs: minutes * minMs,
            kind: .step(TranscriptStep(tool: "wait", intent: "Waiting for the tests", status: status))
        )
    }

    private func step(_ id: String, at minutes: UInt64) -> TranscriptEntry {
        TranscriptEntry(
            id: id,
            tsMs: minutes * minMs,
            kind: .step(TranscriptStep(tool: "read", intent: "Reading the log", status: .ok))
        )
    }

    private func reply(_ id: String, at minutes: UInt64, text: String = "Half of them passed.") -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: minutes * minMs, kind: .reply(text: text, final: true))
    }

    private func items(
        _ entries: [TranscriptEntry],
        working: Bool = false,
        showDetails: Bool = false,
        startCache: JobTimelineStartCache = JobTimelineStartCache()
    ) -> [TranscriptItem] {
        let turns = TranscriptGrouping.turns(entries, working: working, jobStartCache: startCache)
        let flat = turns.flatMap(\.items)
        return JobTimeline.filteringWaitWork(flat, showDetails: showDetails) { item in
            switch item {
            case .job: return .job
            case .work(let work): return .work(work)
            case .note: return .note
            default: return .other
            }
        }
    }

    private func jobs(
        _ entries: [TranscriptEntry],
        working: Bool = false,
        startCache: JobTimelineStartCache = JobTimelineStartCache()
    ) -> [JobTimelineRow] {
        items(entries, working: working, startCache: startCache).compactMap { item in
            if case .job(let row) = item { return row }
            return nil
        }
    }

    private func tag(_ item: TranscriptItem) -> String {
        switch item {
        case .work(let work): return "work:\(work.id)"
        case .job(let job): return "job:\(job.id)"
        case .reply(let id, _, _): return "entry:\(id)"
        case .note(let id, _, _): return "entry:\(id)"
        default: return "other:\(item.id)"
        }
    }

    // Mirror of desktop test 1
    func testReportsShareOneRowWithoutWaitLinesUpToEnd() {
        let entries = [
            start("s", at: 1),
            report("a", at: 2, body: "built"),
            waitStep("w1", at: 3),
            report("b", at: 4, body: "120 passed"),
            waitStep("w2", at: 5),
            report("c", at: 6, body: "251 passed"),
            waitStep("w3", at: 7),
            end("z", at: 9),
            reply("r", at: 10),
        ]
        XCTAssertEqual(items(entries).map(tag), ["work:s", "job:a", "entry:r"])
        let found = jobs(entries)
        XCTAssertEqual(found.count, 1)
        let job = found[0]
        XCTAssertEqual(job.name, "Running all tests")
        XCTAssertEqual(job.reports.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(job.end?.id, "z")
        XCTAssertEqual(JobTimeline.since(for: job), "took 8 min")
        XCTAssertEqual(job.joinedIDs, ["a", "b", "c", "z"])

        // With showDetails enabled, the wait work row stays visible.
        XCTAssertEqual(items(entries, showDetails: true).map(tag), ["work:s", "job:a", "work:w1", "entry:r"])
    }

    // Mirror of desktop test 2
    func testReportAfterReplyBeginsNewTimelineBelowIt() {
        let entries = [
            start("s", at: 1),
            report("a", at: 2, body: "built"),
            reply("r", at: 3),
            report("b", at: 4, body: "120 passed"),
            end("z", at: 5),
        ]
        XCTAssertEqual(items(entries).map(tag), ["work:s", "job:a", "entry:r", "job:b"])
        let found = jobs(entries)
        XCTAssertEqual(found.map(\.name), ["Running all tests", "Running all tests"])
        XCTAssertEqual(found.map { $0.end?.id }, [nil, "z"])
    }

    // Mirror of desktop test 3
    func testTwoJobsAtOnceKeepATimelineEachAndWorkBetweenReportsMerges() {
        let entries = [
            report("a", at: 1, body: "one", label: "job-1"),
            step("x", at: 2),
            report("b", at: 3, body: "two", label: "job-2"),
            step("y", at: 4),
            report("c", at: 5, body: "three", label: "job-1"),
            step("z", at: 6),
        ]
        let summary = items(entries).map { item -> (String, String, Int) in
            switch item {
            case .job(let job): return ("job", job.id, job.reports.count)
            case .work(let work): return ("work", work.id, work.steps.count)
            default: return ("entry", item.id, 0)
            }
        }
        XCTAssertEqual(summary.map(\.0), ["job", "work", "job", "work"])
        XCTAssertEqual(summary.map(\.1), ["a", "x", "b", "y"])
        XCTAssertEqual(summary.map(\.2), [2, 1, 1, 2])
    }

    // Mirror of desktop test 4
    func testSameLabelWithDifferentCommandIsAnotherJob() {
        let entries = [
            report("a", at: 1, body: "one"),
            report("b", at: 2, body: "two", label: "fleet-job-7", command: "bun run a-quite-different-script"),
        ]
        XCTAssertEqual(jobs(entries).map { $0.reports.count }, [1, 1])
    }

    // Mirror of desktop test 5
    func testJobRunsOnlyWhileWorkingAndOpenWithoutEnding() {
        let reports = [start("s", at: 1), report("a", at: 2, body: "built")]
        XCTAssertEqual(jobs(reports, working: true).map(\.running), [true])
        XCTAssertEqual(JobTimeline.since(for: jobs(reports, working: true)[0]), "running for 1 min")
        XCTAssertEqual(jobs(reports, working: false).map(\.running), [false])
        XCTAssertEqual(jobs(reports + [reply("r", at: 3)], working: true).map(\.running), [false])

        // Several endings in one note keep their own line, and still end this job.
        let both = TranscriptEntry(
            id: "z",
            tsMs: 3 * minMs,
            kind: .note(TranscriptNote(
                source: .asyncResult,
                title: "2 background jobs have completed. Resume your work using the results below.",
                body: "── Job fleet-job-7 (x) ──\nok\n── Job other (y) ──\nok"
            ))
        )
        XCTAssertEqual(jobs(reports + [both], working: true).map(\.running), [false])
        XCTAssertEqual(items(reports + [both], working: true).map(\.id), ["s", "a", "z"])
    }

    // Mirror of desktop test 6
    func testWithoutStartStepUsesLabelUntilOlderPageBringsStep() {
        let cache = JobTimelineStartCache()
        let reports = [report("a", at: 2, body: "built"), report("b", at: 3, body: "120 passed")]
        let withoutStart = jobs(reports, startCache: cache)
        XCTAssertEqual(withoutStart.map(\.name), ["fleet-job-7"])
        XCTAssertEqual(withoutStart.map { JobTimeline.since(for: $0) }, [""])

        let withStart = jobs([start("s", at: 1)] + reports, startCache: cache)
        XCTAssertEqual(withStart.map(\.name), ["Running all tests"])
        XCTAssertEqual(withStart.map { JobTimeline.since(for: $0) }, [""])
    }

    // Mirror of desktop test 7
    func testOtherNotesAndEndedJobWithoutReportStayAsTheyWere() {
        let note = TranscriptEntry(
            id: "n",
            tsMs: minMs,
            kind: .note(TranscriptNote(
                source: .other,
                title: "Incoming IRC message from agent `Scout`:",
                body: "hi"
            ))
        )
        XCTAssertEqual(items([note, end("z", at: 2)]).map(tag), ["entry:n", "entry:z"])
        XCTAssertEqual(items([note, waitStep("w", at: 2), reply("r", at: 3)]).map(tag), ["entry:n", "work:w", "entry:r"])
    }

    // Mirror of desktop test 8
    func testLongRunShowsFirstAndLatestAndFoldsMoreOnceEnded() {
        let entries = (0..<17).map { i in
            report("r\(i)", at: UInt64(i + 1), body: "\(i) passed")
        }
        guard let job = jobs(entries).first else { return XCTFail("expected job row") }
        func counts(_ row: JobTimelineRow) -> [Int] {
            let shown = JobTimeline.shownReports(for: row)
            return [shown.before.count, shown.folded.count, shown.after.count]
        }
        XCTAssertEqual(counts(job), [1, 13, 3])

        var ended = job
        let endEntry = end("z", at: 20)
        if case .note(let endNote) = endEntry.kind {
            ended.end = JobTimelineReport(id: endEntry.id, tsMs: endEntry.tsMs, note: endNote)
        }
        XCTAssertEqual(counts(ended), [1, 15, 1])

        var five = job
        five.reports = Array(job.reports.prefix(5))
        XCTAssertEqual(counts(five), [5, 0, 0])

        var threeEnded = ended
        threeEnded.reports = Array(job.reports.prefix(3))
        XCTAssertEqual(counts(threeEnded), [3, 0, 0])
    }

    // Mirror of desktop test 9
    func testReportReadsAsLastNonEmptyLine() {
        let multi = TranscriptNote(source: .other, title: "Background job x (cmd…", body: "building\n251 of 340 passed\n\n")
        XCTAssertEqual(JobTimeline.reportLine(for: multi), "251 of 340 passed")
        let empty = TranscriptNote(source: .other, title: "Background job x (cmd…", body: "")
        XCTAssertEqual(JobTimeline.reportLine(for: empty), "New output")
    }

    func testSupervisedProcessNotesGroupByNameAndRespectHasSinceEnded() {
        let still = TranscriptEntry(
            id: "p1",
            tsMs: 1 * minMs,
            kind: .note(TranscriptNote(
                source: .other,
                title: "Supervised process dev-server is still running",
                body: "listening on :8080"
            ))
        )
        let ended = TranscriptEntry(
            id: "p2",
            tsMs: 2 * minMs,
            kind: .note(TranscriptNote(
                source: .other,
                title: "Supervised process dev-server has since ended",
                body: "process exited"
            ))
        )
        let runningJob = jobs([still], working: true)
        XCTAssertEqual(runningJob.count, 1)
        XCTAssertEqual(runningJob[0].name, "dev-server")
        XCTAssertTrue(runningJob[0].running)
        XCTAssertEqual(JobTimeline.since(for: runningJob[0]), "running")

        let stoppedJob = jobs([still, ended], working: true)
        XCTAssertEqual(stoppedJob.count, 1)
        XCTAssertEqual(stoppedJob[0].reports.map(\.id), ["p1", "p2"])
        XCTAssertFalse(stoppedJob[0].running)
        XCTAssertEqual(JobTimeline.since(for: stoppedJob[0]), "")
    }

    func testReportAfterEndBeginsNewTimelineAndQuietTurnEndDoesNotCloseTimeline() {
        let entries = [
            report("a", at: 1, body: "one"),
            TranscriptEntry(id: "t1", tsMs: 2 * minMs, kind: .turnEnd(status: .done, error: nil)),
            report("b", at: 3, body: "two"),
            end("z", at: 4),
            report("c", at: 5, body: "three"),
        ]
        let found = jobs(entries)
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found[0].reports.map(\.id), ["a", "b"])
        XCTAssertEqual(found[0].end?.id, "z")
        XCTAssertEqual(found[1].reports.map(\.id), ["c"])
        XCTAssertNil(found[1].end)
    }

    func testLiveAndFailedWaitWorkStayVisibleUnderTimeline() {
        let liveEntries = [report("a", at: 1, body: "one"), waitStep("w1", at: 2)]
        XCTAssertEqual(items(liveEntries, working: true).map(tag), ["job:a", "work:w1"])

        let failedWaitEntries = [report("a", at: 1, body: "one"), waitStep("w1", at: 2, status: .error)]
        XCTAssertEqual(items(failedWaitEntries, working: false).map(tag), ["job:a", "work:w1"])
    }

    func testEndLineAndFoldedSearchMatch() {
        let okEnd = TranscriptNote(source: .asyncResult, title: "Background job x (cmd)", body: "done", jobStatuses: ["completed"])
        XCTAssertEqual(JobTimeline.endLine(for: okEnd), JobTimelineEndLine(text: "Finished", state: .finished, sheetTitle: "Background job finished"))

        let failEnd = TranscriptNote(source: .asyncResult, title: "Background job x (cmd)", body: "err", jobStatuses: ["failed"])
        XCTAssertEqual(JobTimeline.endLine(for: failEnd), JobTimelineEndLine(text: "Failed", state: .failed, sheetTitle: "Background job failed"))

        let entries = (0..<8).map { i in
            report("r\(i)", at: UInt64(i + 1), body: i == 3 ? "needle-in-fold" : "line \(i)")
        }
        let job = jobs(entries)[0]
        XCTAssertTrue(job.foldedContainsMatch(query: "needle-in-fold"))
        XCTAssertFalse(job.foldedContainsMatch(query: "line 7"))

        var expanded = Set<String>()
        XCTAssertFalse(job.isFoldOpen(in: expanded))
        job.toggleFold(in: &expanded)
        XCTAssertTrue(job.isFoldOpen(in: expanded))
        job.toggleFold(in: &expanded)
        XCTAssertFalse(job.isFoldOpen(in: expanded))
    }
}
