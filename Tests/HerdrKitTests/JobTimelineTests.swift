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
            case .job(let job): return .job(job)
            case .work(let work): return .work(work)
            case .note, .plan: return .passing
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
        XCTAssertEqual(JobTimeline.since(for: jobs(reports, working: true)[0], nowMs: 40 * minMs), "running for 39 min")
        // A clock behind the machine's does not take back what the reports show.
        XCTAssertEqual(JobTimeline.since(for: jobs(reports, working: true)[0], nowMs: 0), "running for 1 min")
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

    func testRunningJobSinceCountsToNow() {
        let nowMs = UInt64(max(Date().timeIntervalSince1970 * 1000, 0))
        let startEntry = TranscriptEntry(
            id: "s",
            tsMs: nowMs - 40 * minMs,
            kind: .step(TranscriptStep(tool: "bash", intent: "Running all tests", status: .ok, detail: "cd /work\n\(command) --all"))
        )
        let reportEntry = TranscriptEntry(
            id: "a",
            tsMs: nowMs - 39 * minMs,
            kind: .note(TranscriptNote(source: .other, title: "Background job fleet-job-7 (( \(command)…", body: "built"))
        )
        let job = jobs([startEntry, reportEntry], working: true)[0]
        XCTAssertEqual(JobTimeline.since(for: job), "running for 40 min")
    }

    func testServiceClosingLineEndsItsTimelineAndSaysHow() {
        func note(_ id: String, at minutes: UInt64, _ title: String) -> TranscriptEntry {
            TranscriptEntry(id: id, tsMs: minutes * minMs, kind: .note(TranscriptNote(source: .other, title: title, body: "")))
        }
        let running = note("a", at: 1, "Supervised process web is still running. Its output matched /MARK/:")
        func check(_ title: String, expectedEnding: String, expectedState: AgentJobState, line: UInt = #line) {
            let all = [running, waitStep("w1", at: 2), note("z", at: 3, title), waitStep("w2", at: 4)]
            let found = jobs(all, working: true)
            XCTAssertEqual(found.count, 1, line: line)
            let job = found[0]
            XCTAssertEqual(items(all, working: true).map(\.id), ["a", "w1"], line: line)
            XCTAssertFalse(job.running, line: line)
            XCTAssertEqual(job.end?.id, "z", line: line)
            if let endNote = job.end?.note {
                let words = AgentMessages.jobWords(for: endNote)
                XCTAssertEqual(words.ending, expectedEnding, line: line)
                XCTAssertEqual(words.state, expectedState, line: line)
            }
        }
        check("Supervised process web exited with exit code 0.", expectedEnding: "finished", expectedState: .finished)
        check("Supervised process web failed with exit code 1.", expectedEnding: "failed", expectedState: .failed)
        check("Supervised process web exited without an exit code.", expectedEnding: "ended", expectedState: .ended)

        // Another service's end is not this one's.
        let other = jobs([running, note("z", at: 3, "Supervised process api exited with exit code 0.")], working: true)
        XCTAssertEqual(other.map(\.running), [true])
        XCTAssertEqual(other.map { $0.end?.id }, [nil])
    }

    func testANoteWithSeveralServiceEndingsEndsEachAndStaysWhileOneHasNoTimeline() {
        func note(_ id: String, at minutes: UInt64, _ title: String, _ body: String = "") -> TranscriptEntry {
            TranscriptEntry(id: id, tsMs: minutes * minMs, kind: .note(TranscriptNote(source: .other, title: title, body: body)))
        }
        let web = note("a", at: 1, "Supervised process web is still running.")
        let api = note("b", at: 1, "Supervised process api is still running.")
        let both = note("z", at: 3, "Supervised process web exited with exit code 0.", "Supervised process api failed with exit code 3.")
        let found = jobs([web, api, both], working: true)
        XCTAssertEqual(found.map(\.running), [false, false])
        XCTAssertEqual(found.map { $0.end?.id }, ["z", "z/1"])
        XCTAssertEqual(found.compactMap { $0.end.map { AgentMessages.jobWords(for: $0.note).ending } }, ["finished", "failed"])
        XCTAssertEqual(items([web, api, both], working: true).map(\.id), ["a", "b"])
        XCTAssertEqual(items([web, both], working: true).map(\.id), ["a", "z"])
        if case .note(let whole) = both.kind {
            XCTAssertEqual(whole.heading, "2 supervised processes ended, 1 failed")
        }
    }

    func testJobNeverTakesAnotherCommandsName() {
        func names(_ entries: [TranscriptEntry]) -> [String] {
            jobs(entries).map(\.name)
        }
        func bashStep(_ id: String, at minutes: UInt64, _ intent: String, _ detail: String) -> TranscriptEntry {
            TranscriptEntry(
                id: id,
                tsMs: minutes * minMs,
                kind: .step(TranscriptStep(tool: "bash", intent: intent, status: .ok, detail: detail))
            )
        }
        // A note with all of the command in its title; `report` has it cut.
        func told(_ id: String, at minutes: UInt64, _ label: String = "job-1", _ command: String = "bun run test") -> TranscriptEntry {
            TranscriptEntry(
                id: id, tsMs: minutes * minMs,
                kind: .note(TranscriptNote(
                    source: .other, title: "Background job \(label) (\(command)) is still running.", body: "built")))
        }
        // The very command is taken by job-1: a later, longer one that holds it names no second job.
        let veryCommand = bashStep("s1", at: 1, "Running all tests", "bun run test")
        let holdsIt = bashStep("s2", at: 20, "Testing the timeline only", "bun run test test/jobTimeline.test.ts")
        XCTAssertEqual(
            names([veryCommand, told("a", at: 2), holdsIt, told("b", at: 21, "job-2")]), ["Running all tests", "job-2"])
        // The first line of a command that goes on in the next one is not that command.
        for detail in ["bun run test \\\n  test/jobTimeline.test.ts", "bun run test &&\n  git push"] {
            XCTAssertEqual(
                names([veryCommand, bashStep("s2", at: 20, "Something longer", detail), told("a", at: 21)]),
                ["Running all tests"], detail)
        }
        // The same first line in another command: the whole command decides.
        let testStep = bashStep("s1", at: 1, "Testing the app", "cd /work/herdrup-desktop\nbun test --all")
        let statusStep = bashStep("s2", at: 2, "Checking the status", "cd /work/herdrup-desktop\ngit status")
        XCTAssertEqual(
            names([testStep, statusStep, told("a", at: 3, "job-1", "cd /work/herdrup-desktop\\nbun test --all")]),
            ["Testing the app"]
        )
        // bash prints a command again with its own line breaks and spaces.
        let loop = bashStep("s1", at: 1, "Counting to three", "for i in 1 2 3; do sleep 2; echo \"MARK $i\"; done")
        XCTAssertEqual(
            names([loop, told("a", at: 2, "job-1", "for i in 1 2 3;\\ndo\\n    sleep 2; echo \"MARK $i\";\\ndone")]),
            ["Counting to three"]
        )
        // omp leaves a leading "cd dir &&" out of the title. A step that runs more than that is another command.
        for dir in ["/work/app", "\"/work/my app\"", "/work/my\\ app"] {
            let step = bashStep("s1", at: 1, "Testing the app", "cd \(dir) && bun run test")
            XCTAssertEqual(names([step, told("a", at: 2)]), ["Testing the app"], dir)
        }
        for more in ["cd /work/app && bun run test && git push", "cd /work/app || bun run test", "cd /work/app && make && bun run test"] {
            XCTAssertEqual(names([bashStep("s1", at: 1, "Something else", more), told("a", at: 2)]), ["job-1"], more)
        }
        // Two commands that begin alike, and the title is cut before they differ: no guess.
        let long = "/usr/local/bin/fleet-job auto --spare 300s -- env PATH=/opt/swift/usr/bin swift test"
        let relay = bashStep("s1", at: 1, "Testing the relay", "\(long) --filter Relay")
        let chat = bashStep("s2", at: 2, "Testing the chat", "\(long) --filter Chat")
        XCTAssertEqual(names([relay, chat, report("a", at: 3, body: "built", label: "job-1", command: long)]), ["job-1"])
        // The very command beats a later, longer one that holds it.
        let short = bashStep("s1", at: 1, "Running all tests", "bun run test")
        let longer = bashStep("s2", at: 20, "Testing the timeline only", "bun run test test/jobTimeline.test.ts")
        XCTAssertEqual(names([short, longer, told("a", at: 21, "job-1", "bun run test")]), ["Running all tests"])
        // The very command twice, for two different things: no guess.
        let again = bashStep("s2", at: 2, "Testing once more", "bun run test")
        XCTAssertEqual(names([short, again, told("a", at: 3, "job-1", "bun run test")]), ["job-1"])
        // Started again long after: the newest start, and each job keeps the step that started it.
        let later = bashStep("s3", at: 20, "Testing the relay again", "\(long) --filter Relay2")
        XCTAssertEqual(
            names([relay, report("a", at: 2, body: "built", label: "job-1", command: long), later, report("b", at: 21, body: "built", label: "job-2", command: long)]),
            ["Testing the relay", "Testing the relay again"]
        )
        // Two starts within minutes: the second job keeps its label, though the first has claimed one of them.
        XCTAssertEqual(
            names([relay, report("a", at: 1, body: "built", label: "job-1", command: long), chat, report("b", at: 3, body: "built", label: "job-2", command: long)]),
            ["Testing the relay", "job-2"]
        )
        // A job keeps the step that started it while it runs, whatever starts later with the same command.
        XCTAssertEqual(
            names([
                bashStep("s1", at: 1, "First run", "bun run test"), told("a", at: 2, "job-1"), reply("r", at: 3),
                bashStep("s2", at: 20, "Second run", "bun run test"), told("b", at: 21, "job-1"), told("c", at: 22, "job-2"),
            ]),
            ["First run", "First run", "Second run"]
        )
        // A title cuts a long command where the job's label leaves it room: the same command all the same.
        let many = "bun run test " + String(repeating: "--only one/two.test.ts ", count: 8)
        func cut(_ id: String, at minutes: UInt64, _ label: String, room: Int) -> TranscriptEntry {
            TranscriptEntry(
                id: id, tsMs: minutes * minMs,
                kind: .note(TranscriptNote(
                    source: .other, title: "Background job \(label) (\(many.prefix(room))…", body: "built")))
        }
        XCTAssertEqual(
            names([
                bashStep("s1", at: 1, "First run", many), cut("a", at: 2, "job-9", room: 90),
                bashStep("s2", at: 20, "", many), cut("b", at: 21, "job-10", room: 89),
            ]),
            ["First run", "job-10"]
        )
        // A command that ends in a backslash, on many continued lines, is read at once.
        let listing = #"find . -exec ls {} \;"#
        XCTAssertEqual(
            names([
                bashStep("s1", at: 1, "Listing", listing + String(repeating: "\\\n", count: 60) + "echo done"),
                told("a", at: 2, "job-1", listing),
            ]),
            ["job-1"]
        )
        // The same command in the foreground of a later script started no job.
        let foreground = bashStep("s2", at: 20, "Committing", "cd /work\nbun run test\ngit commit -m done")
        XCTAssertEqual(names([short, foreground, told("a", at: 21, "job-1")]), ["Running all tests"])
        // A title that is not cut: a longer command that begins the same is another one.
        XCTAssertEqual(names([longer, told("a", at: 21)]), ["job-1"])
        // It started the job if it sent the command to the background, however that is written.
        for script in ["cd /work; bun run test &", "(\ncd /work\nbun run test\n) &\necho started", "bun run test & disown", "cd /work && (bun run test\n) &"] {
            XCTAssertEqual(names([short, bashStep("s2", at: 20, "Second run", script), told("a", at: 21)]), ["Second run"], script)
        }
        // Run in the foreground or only mentioned, it did not: not even when no other step is there.
        for script in ["cd /work\nbun run test &&\ngit commit -m done", "cd /work\nbun run test &> /tmp/out.log", "cd /work && bun run test | tail -5", "pgrep -f 'bun run test'", "ssh build 'bun run test' &", "echo bun run test \\& more"] {
            let other = bashStep("s2", at: 20, "Something else", script)
            XCTAssertEqual(names([short, other, told("a", at: 21)]), ["Running all tests"], script)
            XCTAssertEqual(names([other, told("a", at: 21)]), ["job-1"], script)
        }
        // A command that ends in a quote.
        let quoted = "ssh build 'tail -f /var/log/app.log'"
        XCTAssertEqual(
            names([bashStep("s1", at: 1, "Earlier run", quoted), bashStep("s2", at: 20, "Second run", "cd /work\n\(quoted) &"), told("a", at: 21, "job-1", quoted)]),
            ["Second run"]
        )
        func ended(at minutes: UInt64) -> TranscriptEntry {
            TranscriptEntry(
                id: "z", tsMs: minutes * minMs,
                kind: .note(TranscriptNote(source: .other, title: "Background job job-1 (bun run test) has since ended", body: "done")))
        }
        // The word that it ended, below a reply, still belongs to the step that started it.
        XCTAssertEqual(
            names([
                bashStep("s1", at: 1, "First run", "bun run test"), told("a", at: 2), reply("r", at: 3),
                bashStep("s2", at: 20, "Second run", "bun run test"), ended(at: 21), told("b", at: 22, "job-2"),
            ]),
            ["First run", "First run", "Second run"]
        )
        // A job that said it has ended is over: the next with its label has its own step.
        XCTAssertEqual(
            names([
                bashStep("s1", at: 1, "First run", "bun run test"), told("a", at: 2), ended(at: 3), reply("r", at: 4),
                bashStep("s2", at: 20, "Second run", "bun run test"), told("b", at: 21),
            ]),
            ["First run", "Second run"]
        )
        // One step that starts two jobs names both; neither takes an older step.
        let old = bashStep("s1", at: 1, "Trying loop b", "bun run loop-b")
        let two = bashStep("s2", at: 60, "Starting both loops", "(bun run loop-a) &\n(bun run loop-b) &")
        XCTAssertEqual(
            names([old, two, told("a", at: 61, "job-1", "bun run loop-a"), told("b", at: 61, "job-2", "bun run loop-b")]),
            ["Starting both loops", "Starting both loops"]
        )
        // What stands between the command and its "&": its own ending, a semicolon, a line break. A
        // quote it does not end in only mentions it.
        for (command, line, name) in [
            ("for i in 1; do sleep 9; done", "(for i in 1; do sleep 9; done;) &\necho on", "Sent it off"),
            ("bash -c 'sleep 90;'", "bash -c 'sleep 90;' &\necho on", "Sent it off"),
            (#"find . -exec ls {} \;"#, #"find . -exec ls {} \; &"# + "\necho on", "Sent it off"),
            ("bun run test:all", "bun run test:all \\\n &\necho on", "Sent it off"),
            ("bash -c 'sleep 90'", #"echo "bash -c 'sleep 90'" & true"#, "Ran it before"),
            (#"grep -c "sleep 90""#, #"echo 'grep -c "sleep 90"' & true"#, "Ran it before"),
        ] {
            XCTAssertEqual(
                names([bashStep("s1", at: 1, "Ran it before", command), bashStep("s2", at: 30, "Sent it off", line), told("a", at: 31, "job-1", command)]),
                [name], command)
        }
        // The same words for both starts: no doubt.
        XCTAssertEqual(
            names([bashStep("s1", at: 1, "Testing the relay", long), bashStep("s2", at: 2, "Testing the relay", long), report("a", at: 3, body: "built", label: "job-1", command: long)]),
            ["Testing the relay"]
        )
        // Started from a script, which counts as the very command: the newest start, not an earlier plain run.
        let script = bashStep("s2", at: 20, "Second run", "cd /work\n(bun run test) &\necho started")
        XCTAssertEqual(names([short, script, told("a", at: 21, "job-1", "bun run test")]), ["Second run"])
        XCTAssertEqual(
            names([short, told("a", at: 2, "job-1", "bun run test"), script, told("b", at: 21, "job-2", "bun run test")]),
            ["Running all tests", "Second run"]
        )
        // The only step that fits started another job: no guess.
        XCTAssertEqual(
            names([short, told("a", at: 2, "job-1", "bun run test"), told("b", at: 21, "job-2", "bun run test")]),
            ["Running all tests", "job-2"]
        )
        // Exact match wins over a rival; only the first line is the same: no guess.
        let exact = bashStep("s1", at: 1, "Running exact", long)
        XCTAssertEqual(names([exact, chat, told("a", at: 3, "job-1", long)]), ["Running exact"])
        let firstLineOnly = bashStep("s1", at: 1, "Running deploy", "cd /work/app-release\n./deploy.sh --prod")
        XCTAssertEqual(
            names([firstLineOnly, told("a", at: 2, "job-1", "cd /work/app-release\\n./other.sh")]),
            ["job-1"]
        )
        // Cache re-evaluates when an older page brings a rival, and preserves claimed steps on hit.
        let cache = JobTimelineStartCache()
        let firstPass = jobs([chat, report("a", at: 3, body: "built", label: "job-1", command: long)], startCache: cache)
        XCTAssertEqual(firstPass.map(\.name), ["Testing the chat"])
        let withOlderRival = jobs([relay, chat, report("a", at: 3, body: "built", label: "job-1", command: long)], startCache: cache)
        XCTAssertEqual(withOlderRival.map(\.name), ["job-1"])
        let claimCache = JobTimelineStartCache()
        let firstJob = jobs([relay, report("a", at: 1, body: "built", label: "job-1", command: long)], startCache: claimCache)
        XCTAssertEqual(firstJob.map(\.name), ["Testing the relay"])
        let secondJob = jobs([relay, report("a", at: 1, body: "built", label: "job-1", command: long), chat, report("b", at: 3, body: "built", label: "job-2", command: long)], startCache: claimCache)
        XCTAssertEqual(secondJob.map(\.name), ["Testing the relay", "job-2"])
    }

    // Mirror of desktop test 7
    func testOtherNotesAndEndedJobWithoutReportStayAsTheyWere() {
        let note = TranscriptEntry(
            id: "n",
            tsMs: minMs,
            kind: .note(TranscriptNote(
                source: .other,
                title: "Late LSP diagnostics arrived after the edit returned:",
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
        let trailed = TranscriptNote(source: .other, title: "Background job x (cmd…", body: "251 of 340 passed\n… plus 12 not shown; read proc://x for the output.\nIt matched too often: `notify` is off for it.")
        XCTAssertEqual(JobTimeline.reportLine(for: trailed), "251 of 340 passed")
    }

    private func raw(_ id: String, at minutes: UInt64, title: String, body: String) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: minutes * minMs, kind: .note(TranscriptNote(source: .other, title: title, body: body)))
    }

    func testJobStaysOneAsItsFirstLineChangesFromRunningToEndedWhereverTheTitleIsCut() {
        // herdr's cut: 119 characters and "…".
        func cut(_ text: String) -> String { text.count > 120 ? text.prefix(119) + "…" : text }
        for length in 4..<120 {
            let command = String(repeating: "x", count: length)
            let states = ["is still running", "is still running", "has since ended"]
            let entries = states.enumerated().map { index, state in
                raw("r\(index)", at: UInt64(index + 1),
                    title: cut("Background job sh-1 (\(command)) \(state). Its output matched /x/:"), body: "x")
            }
            let found = jobs(entries, working: true)
            XCTAssertEqual(found.map(\.reports.count), [3], "command of \(length)")
            if length < 80 { XCTAssertEqual(found.first?.running, false) }
        }
    }

    func testNoteAboutSeveralJobsGivesEachItsOwnReport() {
        func line(_ label: String) -> String {
            "Background job \(label) (run \(label) with everything on) is still running. Its output matched /passed/:"
        }
        func note(_ id: String, at minutes: UInt64, _ labels: [String]) -> TranscriptEntry {
            let parts = labels.enumerated().map { ($0 == 0 ? "" : line($1) + "\n") + "\($1) says \(id)" }
            return raw(id, at: minutes, title: line(labels[0]), body: parts.joined(separator: "\n\n"))
        }
        func seen(_ entries: [TranscriptEntry]) -> [[String]] {
            jobs(entries).map { job in [job.id, job.name] + job.reports.map { JobTimeline.reportLine(for: $0.note) } }
        }
        XCTAssertEqual(
            seen([note("a", at: 1, ["one", "two"]), note("b", at: 2, ["two"]), note("c", at: 3, ["two", "one"])]),
            [["a", "one", "one says a", "one says c"], ["a/1", "two", "two says a", "two says b", "two says c"]])
        // One of them already has a timeline: only the other begins one here.
        XCTAssertEqual(
            seen([note("a", at: 1, ["one"]), step("x", at: 2), note("b", at: 3, ["one", "two"])]),
            [["a", "one", "one says a", "one says b"], ["b/1", "two", "two says b"]])
    }

    func testOnlyAWaitForTheJobIsLeftOut() {
        let thought = TranscriptEntry(id: "t", tsMs: 2 * minMs, kind: .thinking(text: "The second half is slower."))
        XCTAssertEqual(
            items([report("a", at: 1, body: "built"), thought, waitStep("w", at: 3), report("b", at: 4, body: "done")]).map(tag),
            ["job:a", "work:t"])
        XCTAssertEqual(
            items([report("a", at: 1, body: "built"), waitStep("w1", at: 2), report("b", at: 3, body: "passed"),
                   end("z", at: 4), waitStep("w2", at: 5)]).map(tag),
            ["job:a", "work:w1"])
    }

    func testPlanDoesNotEndATimeline() {
        let plan = TranscriptEntry(id: "p", tsMs: 2 * minMs, kind: .plan([]))
        let found = jobs([report("a", at: 1, body: "built"), plan, waitStep("w", at: 3), report("b", at: 4, body: "passed")])
        XCTAssertEqual(found.map(\.reports.count), [2])
    }

    func testTimelineAnOlderPageRekeyedKeepsEveryIDItHeld() {
        let page = [report("b", at: 3, body: "120 passed"), report("c", at: 5, body: "251 passed"), end("z", at: 6)]
        XCTAssertEqual(jobs(page).map(\.joinedIDs), [["b", "c", "z"]])
        XCTAssertEqual(jobs([report("a", at: 2, body: "built")] + page).map(\.joinedIDs), [["a", "b", "c", "z"]])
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

        // Its last report is its end: a wait after it is for something else and stays.
        XCTAssertEqual(items([still, ended, waitStep("w", at: 3)]).map(tag), ["job:p1", "work:w"])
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

    func testAnOpenedFoldStaysOpenWhenAReloadDropsTheFirstReports() {
        let entries = (1..<11).map { report("r\($0)", at: UInt64($0), body: "line \($0)") }
        var expanded = Set<String>()
        jobs(entries)[0].toggleFold(in: &expanded)
        XCTAssertTrue(jobs(Array(entries.dropFirst(2)))[0].isFoldOpen(in: expanded))
    }

    func testAnOpenedFoldStaysOpenWhenAnOlderPageBringsEarlierReports() {
        let page = (3..<11).map { report("r\($0)", at: UInt64($0), body: "line \($0)") }
        let older = (1..<3).map { report("r\($0)", at: UInt64($0), body: "line \($0)") }
        var expanded = Set<String>()
        jobs(page)[0].toggleFold(in: &expanded)
        let whole = jobs(older + page)[0]
        XCTAssertEqual(whole.id, "r1")
        XCTAssertTrue(whole.isFoldOpen(in: expanded))
        // Two opened parts can become one timeline: one press closes it.
        whole.setFoldOpen(true, in: &expanded)
        whole.toggleFold(in: &expanded)
        XCTAssertFalse(whole.isFoldOpen(in: expanded))
        whole.toggleFold(in: &expanded)
        XCTAssertTrue(whole.isFoldOpen(in: expanded))
    }

    func testAnOpenedFoldFurtherUpStaysOpenWhenAReloadLeavesItOut() {
        let older = (1..<9).map { report("a\($0)", at: UInt64($0), body: "line \($0)") }
        let closing = end("z", at: 9)
        let newest = (11..<19).map { report("b\($0)", at: UInt64($0), body: "line \($0)") }
        var expanded = Set<String>()
        jobs(older + [closing] + newest)[0].toggleFold(in: &expanded)
        JobTimelineRow.syncFoldKeys(of: jobs(newest), in: &expanded)
        let whole = jobs(older + [closing] + newest)
        JobTimelineRow.syncFoldKeys(of: whole, in: &expanded)
        XCTAssertEqual(whole.map { $0.isFoldOpen(in: expanded) }, [true, false])
    }

    func testAnOpenedFoldStaysOpenWhenAReloadKeepsOnlyLaterReports() {
        let entries = (1..<21).map { report("r\($0)", at: UInt64($0), body: "line \($0)") }
        var expanded: Set<String> = ["other"]
        jobs(Array(entries.prefix(10)))[0].toggleFold(in: &expanded)
        JobTimelineRow.syncFoldKeys(of: jobs(entries), in: &expanded)
        let reloaded = jobs(Array(entries.dropFirst(11)))
        JobTimelineRow.syncFoldKeys(of: reloaded, in: &expanded)
        XCTAssertTrue(reloaded[0].isFoldOpen(in: expanded))
        XCTAssertTrue(expanded.contains("other"))
    }

    func testAFoldClosedAfterAReloadStaysClosedWhenOlderReportsLoad() {
        let entries = (1..<11).map { report("r\($0)", at: UInt64($0), body: "line \($0)") }
        var expanded = Set<String>()
        jobs(entries)[0].toggleFold(in: &expanded)
        let reloaded = jobs(Array(entries.dropFirst(2)))
        JobTimelineRow.syncFoldKeys(of: reloaded, in: &expanded)
        reloaded[0].toggleFold(in: &expanded)
        JobTimelineRow.syncFoldKeys(of: jobs(entries), in: &expanded)
        XCTAssertFalse(jobs(entries)[0].isFoldOpen(in: expanded))
    }

    func testAFoldOpenedAfterAReloadStaysOpenWhenOlderReportsLoad() {
        let entries = (1..<11).map { report("r\($0)", at: UInt64($0), body: "line \($0)") }
        var expanded = Set<String>()
        jobs(entries)[0].setFoldOpen(false, in: &expanded)
        let reloaded = jobs(Array(entries.dropFirst(2)))
        JobTimelineRow.syncFoldKeys(of: reloaded, in: &expanded)
        reloaded[0].toggleFold(in: &expanded)
        JobTimelineRow.syncFoldKeys(of: jobs(entries), in: &expanded)
        XCTAssertTrue(jobs(entries)[0].isFoldOpen(in: expanded))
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
