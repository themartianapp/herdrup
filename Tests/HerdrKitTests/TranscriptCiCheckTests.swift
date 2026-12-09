import Foundation
import XCTest
@testable import HerdrKit

final class TranscriptCiCheckTests: XCTestCase {

    private func decodePage(_ json: String) throws -> AgentTranscriptPage {
        try JSONDecoder().decode(AgentTranscriptPage.self, from: Data(json.utf8))
    }

    private func decodeCapabilities(_ json: String) throws -> ServerCapabilities {
        try JSONDecoder().decode(ServerCapabilities.self, from: Data(json.utf8))
    }

    // MARK: - Wire decoding & capability parity (`herdr#748`)

    func testServerCapabilitiesDecodesAgentTranscriptCi() throws {
        let on = try decodeCapabilities(#"{"agent_transcript":true,"agent_transcript_ci":true}"#)
        XCTAssertTrue(on.agentTranscriptCi)

        let off = try decodeCapabilities(#"{"agent_transcript_ci":false}"#)
        XCTAssertFalse(off.agentTranscriptCi)

        let older = try decodeCapabilities("{}")
        XCTAssertFalse(older.agentTranscriptCi)
    }

    func testDecodesCiChecksMatchingHerdr748SchemaWithMissingOptionalsAndUnknownEnums() throws {
        let page = try decodePage(#"""
        {
          "type": "agent_transcript",
          "entries": [],
          "before": null,
          "after": "a1",
          "ci_checks": [
            {
              "id": "pr:jerryfane/herdr#748",
              "kind": "pull_request",
              "repo": "jerryfane/herdr",
              "pull_request": 748,
              "run_id": null,
              "title": "Add CI checks panel",
              "branch": "feat/ci-panel",
              "head_sha": "abcdef1234567890",
              "pr_state": "open",
              "url": "https://github.com/jerryfane/herdr/pull/748",
              "status": "running",
              "passed": 2,
              "failed": 1,
              "running": 1,
              "skipped": 0,
              "total": 4,
              "updated_ms": 1700000010000,
              "fetched_ms": 1700000015000,
              "rate_limited": true,
              "jobs": [
                {
                  "name": "cargo test",
                  "status": "failed",
                  "conclusion": "failure",
                  "started_ms": 1700000001000,
                  "completed_ms": 1700000061000,
                  "url": "https://github.com/jerryfane/herdr/actions/runs/99/job/1",
                  "detail": "test_ci_poll failed"
                },
                {
                  "name": "clippy",
                  "status": "running",
                  "started_ms": 1700000005000
                },
                {
                  "name": "future-job",
                  "status": "waiting_for_approval"
                }
              ]
            },
            {
              "id": "run:themartianapp/herdrup/55512",
              "kind": "workflow_run",
              "repo": "themartianapp/herdrup",
              "run_id": 55512,
              "status": "passed",
              "passed": 3,
              "failed": 0,
              "running": 0,
              "skipped": 1,
              "total": 4,
              "updated_ms": 1700000000000
            },
            {
              "id": "future:o/r/1",
              "kind": "deployment_gate",
              "repo": "o/r",
              "status": "pending_review",
              "passed": 0,
              "failed": 0,
              "running": 0,
              "skipped": 0,
              "total": 0,
              "updated_ms": 42
            }
          ]
        }
        """#)

        XCTAssertEqual(page.ciChecks?.count, 3)

        let pr = try XCTUnwrap(page.ciChecks?[0])
        XCTAssertEqual(pr.id, "pr:jerryfane/herdr#748")
        XCTAssertEqual(pr.kind, .pullRequest)
        XCTAssertEqual(pr.repo, "jerryfane/herdr")
        XCTAssertEqual(pr.pullRequest, 748)
        XCTAssertNil(pr.runID)
        XCTAssertEqual(pr.title, "Add CI checks panel")
        XCTAssertEqual(pr.branch, "feat/ci-panel")
        XCTAssertEqual(pr.headSHA, "abcdef1234567890")
        XCTAssertEqual(pr.shortSHA, "abcdef1")
        XCTAssertEqual(pr.prState, "open")
        XCTAssertEqual(pr.url, "https://github.com/jerryfane/herdr/pull/748")
        XCTAssertEqual(pr.status, .running)
        XCTAssertTrue(pr.isActive)
        XCTAssertEqual(pr.passed, 2)
        XCTAssertEqual(pr.failed, 1)
        XCTAssertEqual(pr.running, 1)
        XCTAssertEqual(pr.skipped, 0)
        XCTAssertEqual(pr.total, 4)
        XCTAssertEqual(pr.updatedMs, 1700000010000)
        XCTAssertEqual(pr.fetchedMs, 1700000015000)
        XCTAssertTrue(pr.rateLimited)
        XCTAssertEqual(pr.jobs.count, 3)
        XCTAssertEqual(pr.jobs[0].conclusion, "failure")
        XCTAssertEqual(pr.jobs[0].detail, "test_ci_poll failed")
        XCTAssertEqual(pr.jobs[1].status, .running)
        XCTAssertNil(pr.jobs[1].completedMs)
        XCTAssertEqual(pr.jobs[2].status, .unknown, "unrecognized job status must decode forward-compatibly to .unknown")

        let wf = try XCTUnwrap(page.ciChecks?[1])
        XCTAssertEqual(wf.kind, .workflowRun)
        XCTAssertEqual(wf.runID, 55512)
        XCTAssertEqual(wf.status, .passed)
        XCTAssertFalse(wf.rateLimited, "omitted rate_limited defaults to false")
        XCTAssertTrue(wf.jobs.isEmpty, "omitted jobs defaults to empty array")

        let future = try XCTUnwrap(page.ciChecks?[2])
        XCTAssertEqual(future.kind, .unknown, "unrecognized kind must decode to .unknown")
        XCTAssertEqual(future.status, .unknown, "unrecognized status must decode to .unknown")
        XCTAssertTrue(future.isFinished, "unknown CI status folds with finished targets")

        let without = try decodePage(#"{"type":"agent_transcript","entries":[],"before":null,"after":"a"}"#)
        XCTAssertNil(without.ciChecks)
    }

    // MARK: - TranscriptStore live metadata

    @MainActor
    func testCiChecksAreLiveMetadataThatOlderPagesNeverRollBack() async throws {
        func pageJSON(_ entries: String = "", before: String? = nil, ciChecks: String? = nil) -> String {
            let beforeField = before.map { #""\#($0)""# } ?? "null"
            let ciField = ciChecks.map { #","ci_checks":\#($0)"# } ?? ""
            return #"{"id":"x","result":{"type":"agent_transcript","entries":[\#(entries)],"before":\#(beforeField),"after":"a"\#(ciField)}}"#
        }
        let runningCheck = #"{"id":"pr:o/r#1","kind":"pull_request","repo":"o/r","pull_request":1,"status":"running","passed":0,"failed":0,"running":1,"skipped":0,"total":1,"updated_ms":100}"#
        let passedCheck = #"{"id":"pr:o/r#1","kind":"pull_request","repo":"o/r","pull_request":1,"status":"passed","passed":1,"failed":0,"running":0,"skipped":0,"total":1,"updated_ms":200}"#
        let staleOlderCheck = #"{"id":"pr:o/r#0","kind":"pull_request","repo":"o/r","pull_request":0,"status":"failed","passed":0,"failed":1,"running":0,"skipped":0,"total":1,"updated_ms":10}"#
        let entry1 = #"{"id":"r1","ts_ms":1,"kind":"reply","text":"hi","final":true}"#
        let olderEntry = #"{"id":"older","ts_ms":0,"kind":"reply","text":"old","final":true}"#

        var round = 0
        let transport = ScriptedCiTransport { params in
            if params["before"] != nil {
                return pageJSON(olderEntry, ciChecks: "[\(staleOlderCheck)]")
            }
            defer { round += 1 }
            switch round {
            case 0: return pageJSON(entry1, before: "older", ciChecks: "[\(runningCheck)]")
            case 1: return pageJSON(before: "older", ciChecks: "[\(passedCheck)]")
            default: return pageJSON()
            }
        }
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent")
        var changes = 0
        store.onChange = { changes += 1 }

        await store.refresh(client: client)
        XCTAssertEqual(store.ciChecks.map(\.id), ["pr:o/r#1"])
        XCTAssertEqual(store.ciChecks.first?.status, .running)

        changes = 0
        await store.refresh(client: client)
        XCTAssertEqual(store.ciChecks.first?.status, .passed)
        XCTAssertGreaterThan(changes, 0, "a ciChecks update alone must notify observers")

        try await store.loadOlder(client: client)
        XCTAssertEqual(store.ciChecks.map(\.id), ["pr:o/r#1"], "older page must never roll back ciChecks")
        XCTAssertEqual(store.ciChecks.first?.status, .passed)

        await store.refresh(client: client)
        XCTAssertTrue(store.ciChecks.isEmpty, "a live page omitting ci_checks clears them")
    }

    @MainActor
    func testShowCachedRestoresCiChecksAndIdenticalReloadSkipsRedraw() {
        let check = TranscriptCiCheck(id: "pr:o/r#7", kind: .pullRequest, repo: "o/r",
                                      pullRequest: 7, status: .running, running: 1, total: 1, updatedMs: 50)
        let page = AgentTranscriptPage(entries: [], after: "a1", ciChecks: [check])
        let store = TranscriptStore(target: "agent")
        store.showCached(page)
        XCTAssertEqual(store.ciChecks, [check])

        store.applyNewest(page)
        var changes = 0
        store.onChange = { changes += 1 }
        store.applyNewest(page)
        XCTAssertEqual(changes, 0, "identical reload including ciChecks should not trigger redundant onChange")

        let updated = TranscriptCiCheck(id: "pr:o/r#7", kind: .pullRequest, repo: "o/r",
                                        pullRequest: 7, status: .passed, passed: 1, total: 1, updatedMs: 60)
        store.applyNewest(AgentTranscriptPage(entries: [], after: "a1", ciChecks: [updated]))
        XCTAssertEqual(changes, 1, "changed ciChecks on reload must notify observers")
        XCTAssertEqual(store.ciChecks, [updated])
    }

    // MARK: - Strict URL safety & guest access policy

    func testURLValidationAllowsStrictHttpsGitHubOnly() {
        let valid = [
            "https://github.com/jerryfane/herdr/pull/748",
            "https://github.com/jerryfane/herdr/actions/runs/12345/job/67890",
            "https://github.com/themartianapp/herdrup/runs/999?check_suite_focus=true#step:4:1",
            "HTTPS://GITHUB.COM/owner/repo/pull/1",
        ]
        for raw in valid {
            let url = TranscriptCiURL.validated(raw)
            XCTAssertNotNil(url, "expected valid GitHub URL: \(raw)")
            XCTAssertEqual(url?.scheme?.lowercased(), "https")
            XCTAssertEqual(url?.host?.lowercased(), "github.com")
        }

        let rejected: [String?] = [
            nil,
            "",
            "   ",
            "http://github.com/owner/repo/pull/1",
            "javascript:alert(1)",
            "javascript://github.com/%0aalert(1)",
            "file:///etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "ftp://github.com/owner/repo",
            "https://evil.com/owner/repo",
            "https://evil.com/github.com/owner/repo",
            "https://github.com.evil.com/owner/repo",
            "https://evilgithub.com/owner/repo",
            "https://api.github.com/repos/owner/repo",
            "https://gist.github.com/owner/123",
            "https://github.com./owner/repo",
            "https://github.com@evil.com/owner/repo",
            "https://user:pass@github.com/owner/repo",
            "https://github.com:443/owner/repo",
            "https://github.com:8443/owner/repo",
            "https://github.com",
            "https://github.com/",
            "//github.com/owner/repo",
            "/owner/repo/pull/1",
            "https://github.com/owner/repo\\evil",
            "https://github.com/owner/repo\nhttps://evil.com",
            "https://github.com/owner/repo with space",
            " https://github.com/owner/repo",
        ]
        for raw in rejected {
            XCTAssertNil(TranscriptCiURL.validated(raw), "must reject unsafe URL: \(String(describing: raw))")
        }
    }

    func testGuestAccessPolicyBlocksDetailSheetAndExternalURLs() {
        let validURL = "https://github.com/jerryfane/herdr/actions/runs/1/job/2"
        XCTAssertTrue(TranscriptCiAccessPolicy.canOpenDetail(isGuest: false))
        XCTAssertFalse(TranscriptCiAccessPolicy.canOpenDetail(isGuest: true))
        XCTAssertNotNil(TranscriptCiAccessPolicy.externalURL(for: validURL, isGuest: false))
        XCTAssertNil(TranscriptCiAccessPolicy.externalURL(for: validURL, isGuest: true))
        XCTAssertNil(TranscriptCiAccessPolicy.externalURL(for: "javascript:alert(1)", isGuest: false))
    }

    // MARK: - Presentation, partitioning, timers, live sheet resolution

    func testCardModelPartitionsActiveFirstAndFoldsFinishedBelow() {
        let checks = [
            TranscriptCiCheck(id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1, status: .running),
            TranscriptCiCheck(id: "pr:o/r#2", kind: .pullRequest, repo: "o/r", pullRequest: 2, status: .passed),
            TranscriptCiCheck(id: "pr:o/r#3", kind: .pullRequest, repo: "o/r", pullRequest: 3, status: .queued),
            TranscriptCiCheck(id: "pr:o/r#4", kind: .pullRequest, repo: "o/r", pullRequest: 4, status: .failed),
            TranscriptCiCheck(id: "pr:o/r#5", kind: .pullRequest, repo: "o/r", pullRequest: 5, status: .cancelled),
            TranscriptCiCheck(id: "pr:o/r#6", kind: .pullRequest, repo: "o/r", pullRequest: 6, status: .unknown),
        ]
        let card = TranscriptCiCardModel(checks)
        XCTAssertEqual(card.active.map(\.id), ["pr:o/r#1", "pr:o/r#3"])
        XCTAssertEqual(card.finished.map(\.id), ["pr:o/r#2", "pr:o/r#4", "pr:o/r#5", "pr:o/r#6"])
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 RUNNING · 1 QUEUED")
        XCTAssertEqual(card.accessibilityHeaderLabel, "CI checks, 1 running, 1 queued")
        XCTAssertEqual(card.counts.finishedDisclosureLabel, "4 finished · 1 failed")

        let allPassed = TranscriptCiCardModel([
            TranscriptCiCheck(id: "pr:o/r#10", kind: .pullRequest, repo: "o/r", pullRequest: 10, status: .passed),
            TranscriptCiCheck(id: "pr:o/r#11", kind: .pullRequest, repo: "o/r", pullRequest: 11, status: .passed),
        ])
        XCTAssertTrue(allPassed.active.isEmpty)
        XCTAssertEqual(allPassed.headerTitle, "CI CHECKS · 2 PASSED")
        XCTAssertEqual(allPassed.counts.finishedDisclosureLabel, "2 finished")
    }

    func testElapsedAnchorPrefersEarliestNonZeroJobStartOverUpdatedMs() {
        let withJobs = TranscriptCiCheck(
            id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1,
            status: .running, updatedMs: 90_000,
            jobs: [
                TranscriptCiJob(name: "late", status: .running, startedMs: 50_000),
                TranscriptCiJob(name: "zero", status: .queued, startedMs: 0),
                TranscriptCiJob(name: "early", status: .passed, startedMs: 20_000, completedMs: 40_000),
            ]
        )
        XCTAssertEqual(withJobs.elapsedAnchorMs, 20_000)
        XCTAssertEqual(TranscriptCiCheckPresentation.activeElapsedText(for: withJobs, nowMs: 140_000), "2 min")

        let noJobs = TranscriptCiCheck(id: "pr:o/r#2", kind: .pullRequest, repo: "o/r", pullRequest: 2,
                                       status: .queued, updatedMs: 10_000)
        XCTAssertEqual(noJobs.elapsedAnchorMs, 10_000)
        XCTAssertEqual(TranscriptCiCheckPresentation.activeElapsedText(for: noJobs, nowMs: 25_000), "15 s")
        XCTAssertEqual(TranscriptCiCheckPresentation.activeElapsedText(for: noJobs, nowMs: 5_000), "queued")
    }

    func testResolveLiveCheckUpdatesInPlaceAndRetainsLastKnownWhenDropped() {
        let initial = TranscriptCiCheck(id: "pr:o/r#748", kind: .pullRequest, repo: "o/r",
                                        pullRequest: 748, status: .running, running: 1, total: 1, updatedMs: 100)
        let refreshed = TranscriptCiCheck(id: "pr:o/r#748", kind: .pullRequest, repo: "o/r",
                                          pullRequest: 748, status: .passed, passed: 1, total: 1, updatedMs: 200)
        let other = TranscriptCiCheck(id: "pr:o/r#749", kind: .pullRequest, repo: "o/r",
                                      pullRequest: 749, status: .running, running: 1, total: 1, updatedMs: 300)

        let live = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#748",
                                                                  in: [other, refreshed],
                                                                  lastKnown: initial)
        XCTAssertTrue(live.isLive)
        XCTAssertEqual(live.check, refreshed)

        let dropped = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#748",
                                                                     in: [other],
                                                                     lastKnown: refreshed)
        XCTAssertFalse(dropped.isLive)
        XCTAssertEqual(dropped.check, refreshed, "retains lastKnown snapshot when target leaves capped list")
    }

    func testJobRowsDisambiguateDuplicateNamesFormatConclusionsAndRespectGuestPolicy() {
        let jobs = [
            TranscriptCiJob(name: "test", status: .failed, conclusion: "timed_out",
                            startedMs: 1_000, completedMs: 121_000,
                            url: "https://github.com/o/r/actions/runs/1/job/1", detail: "exceeded 2m"),
            TranscriptCiJob(name: "test", status: .running, startedMs: 5_000,
                            url: "javascript:alert(1)"),
            TranscriptCiJob(name: "lint", status: .passed, conclusion: "success",
                            startedMs: 1_000, completedMs: 16_000,
                            url: "https://github.com/o/r/actions/runs/1/job/3"),
        ]
        let rows = TranscriptCiJobRow.rows(for: jobs)
        XCTAssertEqual(rows.map(\.id), ["test", "test#2", "lint"])
        XCTAssertEqual(rows[0].statusLabel, "timed out")
        XCTAssertEqual(rows[0].subtitle(), "timed out · 2 min")
        XCTAssertEqual(rows[0].detail, "exceeded 2m")
        XCTAssertNotNil(rows[0].externalURL(isGuest: false))
        XCTAssertNil(rows[0].externalURL(isGuest: true))

        XCTAssertEqual(rows[1].subtitle(nowMs: 35_000), "running · 30 s")
        XCTAssertNil(rows[1].externalURL(isGuest: false), "javascript URL must never be exposed")

        XCTAssertEqual(rows[2].statusLabel, "passed")
        XCTAssertEqual(rows[2].subtitle(), "passed · 15 s")
    }

    func testDurationFormattingMatchesChatDayConventions() {
        XCTAssertEqual(TranscriptCiDuration.format(ms: 0), "1 s")
        XCTAssertEqual(TranscriptCiDuration.format(ms: 999), "1 s")
        XCTAssertEqual(TranscriptCiDuration.format(ms: 42_000), "42 s")
        XCTAssertEqual(TranscriptCiDuration.format(ms: 60_000), "1 min")
        XCTAssertEqual(TranscriptCiDuration.format(ms: 3_599_000), "59 min")
        XCTAssertEqual(TranscriptCiDuration.format(ms: 3_600_000), "1 h")
        XCTAssertEqual(TranscriptCiDuration.format(ms: 5_400_000), "1 h 30 min")
    }

    // MARK: - Deterministic seeded property / fuzz test (320 randomized iterations)

    func testSeededPropertyFuzz320PayloadsAndURLs() throws {
        var rng = SplitMix64(seed: 0xC1_C4EC_5_2026_1208)
        let statuses = ["queued", "running", "passed", "failed", "cancelled", "unknown", "future_state", ""]
        let kinds = ["pull_request", "workflow_run", "deployment", "merge_queue", ""]
        let conclusions: [String?] = [nil, "", "success", "failure", "timed_out", "action_required", "skipped", "neutral", "weird_state"]
        let urlPool: [String?] = [
            nil,
            "",
            "https://github.com/owner/repo/pull/12",
            "https://github.com/owner/repo/actions/runs/42/job/7",
            "HTTPS://GITHUB.COM/a/b/c?x=1#y",
            "http://github.com/owner/repo/pull/12",
            "javascript:alert(1)",
            "file:///etc/hosts",
            "https://github.com.attacker.test/owner/repo",
            "https://sub.github.com/owner/repo",
            "https://github.com@attacker.test/owner/repo",
            "https://user@github.com/owner/repo",
            "https://github.com:8443/owner/repo",
            "https://github.com/",
            "https://github.com/owner/repo\\bad",
            "https://github.com/owner/repo\r\nHost: evil.com",
            "data:text/html;base64,PHNjcmlwdD4=",
        ]
        let jobNames = ["build", "test", "lint", "e2e", "🚀 deploy", ""]

        let start = Date()
        for iteration in 0..<320 {
            let checkCount = Int(rng.next() % 7)
            var checkDicts: [[String: Any]] = []
            for cIdx in 0..<checkCount {
                let jobCount = Int(rng.next() % 12)
                var jobDicts: [[String: Any]] = []
                for _ in 0..<jobCount {
                    var job: [String: Any] = [
                        "name": jobNames[Int(rng.next() % UInt64(jobNames.count))],
                        "status": statuses[Int(rng.next() % UInt64(statuses.count))],
                    ]
                    if let conc = conclusions[Int(rng.next() % UInt64(conclusions.count))] {
                        job["conclusion"] = conc
                    }
                    if rng.next() % 2 == 0 {
                        let s = rng.next() % 10_000_000
                        job["started_ms"] = s
                        if rng.next() % 2 == 0 {
                            job["completed_ms"] = rng.next() % 20_000_000
                        }
                    }
                    if let url = urlPool[Int(rng.next() % UInt64(urlPool.count))] {
                        job["url"] = url
                    }
                    if rng.next() % 3 == 0 {
                        job["detail"] = rng.next() % 2 == 0 ? "   " : "step \(rng.next() % 50)"
                    }
                    jobDicts.append(job)
                }

                var check: [String: Any] = [
                    "id": "item:\(iteration):\(cIdx)",
                    "kind": kinds[Int(rng.next() % UInt64(kinds.count))],
                    "repo": rng.next() % 4 == 0 ? "" : "org/repo-\(cIdx)",
                    "status": statuses[Int(rng.next() % UInt64(statuses.count))],
                    "passed": Int(rng.next() % 20),
                    "failed": Int(rng.next() % 20),
                    "running": Int(rng.next() % 20),
                    "skipped": Int(rng.next() % 20),
                    "total": Int(rng.next() % 40),
                    "updated_ms": rng.next() % 2_000_000_000_000,
                ]
                if rng.next() % 2 == 0 { check["pull_request"] = rng.next() % 5000 }
                if rng.next() % 2 == 0 { check["run_id"] = rng.next() % 999_999 }
                if rng.next() % 2 == 0 { check["title"] = rng.next() % 3 == 0 ? "  " : "Title \(cIdx)" }
                if rng.next() % 2 == 0 { check["branch"] = "feat/b-\(cIdx)" }
                if rng.next() % 2 == 0 { check["head_sha"] = "deadbeef123456" }
                if rng.next() % 2 == 0 { check["pr_state"] = "open" }
                if let url = urlPool[Int(rng.next() % UInt64(urlPool.count))] { check["url"] = url }
                if rng.next() % 2 == 0 { check["rate_limited"] = (rng.next() % 2 == 0) }
                if rng.next() % 3 != 0 { check["jobs"] = jobDicts }
                checkDicts.append(check)
            }

            let envelope: [String: Any] = [
                "type": "agent_transcript",
                "entries": [],
                "before": NSNull(),
                "after": "a\(iteration)",
                "ci_checks": checkDicts,
            ]
            let data = try JSONSerialization.data(withJSONObject: envelope)
            let page = try JSONDecoder().decode(AgentTranscriptPage.self, from: data)
            let checks = try XCTUnwrap(page.ciChecks)
            XCTAssertEqual(checks.count, checkCount)

            let card = TranscriptCiCardModel(checks)
            XCTAssertEqual(card.active.count + card.finished.count, checks.count)
            XCTAssertEqual(card.counts.active, card.active.count)
            XCTAssertEqual(card.counts.finished, card.finished.count)
            XCTAssertTrue(card.active.allSatisfy(\.status.isActive))
            XCTAssertTrue(card.finished.allSatisfy { !$0.status.isActive })
            XCTAssertTrue(card.headerTitle.hasPrefix("CI CHECKS · "))

            let nowMs: UInt64 = 1_750_000_000_000
            for check in checks {
                XCTAssertFalse(TranscriptCiCheckPresentation.rowTitle(for: check).isEmpty)
                XCTAssertFalse(TranscriptCiCheckPresentation.finishedOutcome(for: check).isEmpty)
                XCTAssertFalse(TranscriptCiCheckPresentation.activeElapsedText(for: check, nowMs: nowMs).isEmpty)

                // Guest MUST NEVER receive an external URL.
                XCTAssertNil(TranscriptCiAccessPolicy.externalURL(for: check.url, isGuest: true))
                if let ownerURL = TranscriptCiAccessPolicy.externalURL(for: check.url, isGuest: false) {
                    XCTAssertEqual(ownerURL.scheme?.lowercased(), "https")
                    XCTAssertEqual(ownerURL.host?.lowercased(), "github.com")
                    XCTAssertNil(ownerURL.user)
                    XCTAssertNil(ownerURL.password)
                    XCTAssertNil(ownerURL.port)
                    XCTAssertTrue(ownerURL.absoluteString.lowercased().hasPrefix("https://github.com/"))
                }

                let rows = TranscriptCiJobRow.rows(for: check.jobs)
                XCTAssertEqual(rows.count, check.jobs.count)
                XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "job row IDs must always be unique")
                for row in rows {
                    XCTAssertFalse(row.statusLabel.isEmpty)
                    XCTAssertFalse(row.subtitle(nowMs: nowMs).isEmpty)
                    XCTAssertNil(row.externalURL(isGuest: true))
                    if let jobURL = row.externalURL(isGuest: false) {
                        XCTAssertEqual(jobURL.scheme?.lowercased(), "https")
                        XCTAssertEqual(jobURL.host?.lowercased(), "github.com")
                        XCTAssertNil(jobURL.user)
                        XCTAssertNil(jobURL.port)
                    }
                }
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0, "320-iteration property fuzz must stay fast/linear")
    }
}

/// Deterministic PRNG for property/fuzz tests.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }
}

private final class ScriptedCiTransport: HerdrTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let responder: ([String: Any]) -> String

    init(_ responder: @escaping ([String: Any]) -> String) {
        self.responder = responder
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
        let params = obj["params"] as? [String: Any] ?? [:]
        return lock.withLock { responder(params) }
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
