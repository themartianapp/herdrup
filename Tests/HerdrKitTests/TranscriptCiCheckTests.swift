import Foundation
import XCTest
@testable import HerdrKit

final class TranscriptCiCheckTests: XCTestCase {

    private func decodePage(_ json: String) throws -> AgentTranscriptPage {
        try JSONDecoder().decode(AgentTranscriptPage.self, from: Data(json.utf8))
    }

    private func live(_ check: TranscriptCiCheck, isActivelyChecking: Bool = false) -> TranscriptCiLiveResolution {
        TranscriptCiLiveResolution(liveMatch: check, lastKnown: check, isActivelyChecking: isActivelyChecking)
    }

    private func liveJobs(_ jobs: [TranscriptCiJob], status: TranscriptCiCheckStatus = .running) -> TranscriptCiLiveResolution {
        let check = TranscriptCiCheck(id: "pr:o/r#999", kind: .pullRequest, repo: "o/r",
                                      pullRequest: 999, status: status, jobs: jobs)
        return live(check)
    }

    // MARK: - Wire decoding (`herdr#748`)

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
        XCTAssertFalse(future.isFinished, "unconfirmed unknown CI status must not be classified as finished")
        XCTAssertTrue(future.isActive, "unconfirmed unknown CI status stays visible in the active section")

        let omittedEnums = try decodePage(#"""
        {
          "type": "agent_transcript",
          "entries": [],
          "before": null,
          "after": "a2",
          "ci_checks": [
            {
              "id": "omitted:o/r/1",
              "repo": "o/r",
              "jobs": [{"name": "no-status"}]
            }
          ]
        }
        """#)
        let omitted = try XCTUnwrap(omittedEnums.ciChecks?.first)
        XCTAssertEqual(omitted.kind, .unknown, "omitted kind must decode to .unknown")
        XCTAssertEqual(omitted.status, .unknown, "omitted status must decode to .unknown")
        XCTAssertEqual(omitted.jobs.first?.status, .unknown, "omitted job status must decode to .unknown")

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
        XCTAssertTrue(TranscriptCiAccessPolicy.canOpenDetail(isGuest: true, guestTools: true))
        XCTAssertNotNil(TranscriptCiAccessPolicy.externalURL(for: validURL, isGuest: false))
        XCTAssertNil(TranscriptCiAccessPolicy.externalURL(for: validURL, isGuest: true))
        XCTAssertNotNil(TranscriptCiAccessPolicy.externalURL(for: validURL, isGuest: true, guestTools: true))
        XCTAssertNil(TranscriptCiAccessPolicy.externalURL(for: "javascript:alert(1)", isGuest: false))
        XCTAssertNil(TranscriptCiAccessPolicy.externalURL(for: "javascript:alert(1)", isGuest: true, guestTools: true))
    }

    // MARK: - Presentation, partitioning, timers, live sheet resolution

    func testCardModelPartitionsActiveFirstAndFoldsFinishedBelow() {
        let checks = [
            TranscriptCiCheck(id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1, status: .running),
            TranscriptCiCheck(id: "pr:o/r#2", kind: .pullRequest, repo: "o/r", pullRequest: 2, status: .passed),
            TranscriptCiCheck(id: "pr:o/r#3", kind: .pullRequest, repo: "o/r", pullRequest: 3, status: .queued),
            TranscriptCiCheck(id: "pr:o/r#4", kind: .pullRequest, repo: "o/r", pullRequest: 4, status: .failed),
            TranscriptCiCheck(id: "pr:o/r#5", kind: .pullRequest, repo: "o/r", pullRequest: 5, status: .cancelled),
            TranscriptCiCheck(id: "pr:o/r#6", kind: .pullRequest, repo: "o/r", pullRequest: 6, status: .unknown, fetchedMs: 1_000),
            TranscriptCiCheck(id: "pr:o/r#7", kind: .pullRequest, repo: "o/r", pullRequest: 7, status: .unknown),
        ]
        let card = TranscriptCiCardModel(checks, activeColdIDs: ["pr:o/r#7"])
        XCTAssertEqual(card.active.map(\.id), ["pr:o/r#1", "pr:o/r#3", "pr:o/r#6", "pr:o/r#7"])
        XCTAssertEqual(card.finished.map(\.id), ["pr:o/r#2", "pr:o/r#4", "pr:o/r#5"])
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 RUNNING · 1 QUEUED · 1 CHECKING · 1 UNKNOWN")
        XCTAssertEqual(card.accessibilityHeaderLabel, "CI checks, 1 running, 1 queued, 1 checking, 1 unknown")
        XCTAssertEqual(card.counts.finishedDisclosureLabel, "3 finished · 1 failed")

        // When pr:o/r#7 is no longer actively cold-polling (e.g. settled 404), it counts under UNKNOWN.
        let settledCard = TranscriptCiCardModel(checks)
        XCTAssertEqual(settledCard.headerTitle, "CI CHECKS · 1 RUNNING · 1 QUEUED · 2 UNKNOWN")
        XCTAssertEqual(settledCard.counts.checking, 0)
        XCTAssertEqual(settledCard.counts.unknown, 2)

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
        XCTAssertEqual(live.liveMatch, refreshed)
        XCTAssertEqual(live.check, refreshed)

        let dropped = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#748",
                                                                     in: [other],
                                                                     lastKnown: refreshed)
        XCTAssertFalse(dropped.isLive)
        XCTAssertNil(dropped.liveMatch)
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
        let rows = TranscriptCiJobRow.rows(for: liveJobs(jobs))
        XCTAssertEqual(rows.map(\.id), [
            "url:43:https://github.com/o/r/actions/runs/1/job/1:4:test:0",
            "url:19:javascript:alert(1):4:test:0",
            "url:43:https://github.com/o/r/actions/runs/1/job/3:4:lint:0",
        ])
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
        XCTAssertEqual(TranscriptDuration.format(ms: 0), "1 s")
        XCTAssertEqual(TranscriptDuration.format(ms: 999), "1 s")
        XCTAssertEqual(TranscriptDuration.format(ms: 42_000), "42 s")
        XCTAssertEqual(TranscriptDuration.format(ms: 60_000), "1 min")
        XCTAssertEqual(TranscriptDuration.format(ms: 3_599_000), "59 min")
        XCTAssertEqual(TranscriptDuration.format(ms: 3_600_000), "1 h")
        XCTAssertEqual(TranscriptDuration.format(ms: 5_400_000), "1 h 30 min")
    }

    // MARK: - Regression tests for F1, F2, F3

    func testF1FailedRollupWithOutstandingJobsStaysActivePollsFastAndUsesPendingWording() {
        let failingInProgress = TranscriptCiCheck(
            id: "pr:o/r#101", kind: .pullRequest, repo: "o/r", pullRequest: 101,
            status: .failed, passed: 1, failed: 1, running: 2, skipped: 0, total: 4, updatedMs: 1_000
        )
        XCTAssertTrue(failingInProgress.isInProgress, "failed rollup with running > 0 is still in progress")
        XCTAssertTrue(failingInProgress.isActive, "failed rollup with running > 0 must remain active (10s poll, open section)")
        XCTAssertFalse(failingInProgress.isFinished, "failed rollup with running > 0 must not be classified as finished")
        XCTAssertEqual(failingInProgress.tone, .died, "failure tone must be preserved while jobs are still pending")

        let card = TranscriptCiCardModel([failingInProgress])
        XCTAssertEqual(card.active.map(\.id), ["pr:o/r#101"])
        XCTAssertTrue(card.finished.isEmpty, "failed rollup with running > 0 must not fold into finished")
        XCTAssertEqual(card.counts.finished, 0)
        XCTAssertEqual(card.counts.failing, 1)
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 FAILING")
        XCTAssertEqual(
            TranscriptCiCheckPresentation.countsSummary(for: failingInProgress),
            "1 failed · 2 pending · 1/4 passed",
            "combined wire running count (executing + queued) must use 'pending' wording"
        )
        XCTAssertEqual(
            TranscriptCiCheckPresentation.sheetStatusSummary(for: live(failingInProgress)),
            "Failing · 1 failed · 2 pending · 1/4 passed"
        )
        XCTAssertEqual(
            TranscriptCiCheckPresentation.rowActiveTrailingText(for: failingInProgress, nowMs: 121_000),
            "failing · 2 min"
        )

        // When a failing-in-progress check sits alongside a finished passing check, the finished
        // disclosure must NOT misattribute the active failure to the finished section.
        let passed = TranscriptCiCheck(
            id: "pr:o/r#102", kind: .pullRequest, repo: "o/r", pullRequest: 102,
            status: .passed, passed: 3, failed: 0, running: 0, skipped: 0, total: 3, updatedMs: 1_000
        )
        let mixedCard = TranscriptCiCardModel([failingInProgress, passed])
        XCTAssertEqual(mixedCard.active.map(\.id), ["pr:o/r#101"])
        XCTAssertEqual(mixedCard.finished.map(\.id), ["pr:o/r#102"])
        XCTAssertEqual(mixedCard.counts.finishedDisclosureLabel, "1 finished")

        // A running check that already has failed > 0 also preserves failure tone.
        let runningWithFailure = TranscriptCiCheck(
            id: "pr:o/r#103", kind: .pullRequest, repo: "o/r", pullRequest: 103,
            status: .running, passed: 1, failed: 1, running: 1, total: 3, updatedMs: 1_000
        )
        XCTAssertEqual(runningWithFailure.tone, .died)
        XCTAssertTrue(runningWithFailure.isInProgress)
        XCTAssertEqual(TranscriptCiCardModel([runningWithFailure]).counts.failing, 1)
    }

    func testF2UnknownCheckIsNeverFinishedAndStaysVisibleInActiveSection() {
        let unconfirmed = TranscriptCiCheck(
            id: "pr:o/r#202", kind: .pullRequest, repo: "o/r", pullRequest: 202,
            status: .unknown, updatedMs: 1_000, fetchedMs: 1_000
        )
        XCTAssertFalse(unconfirmed.isFinished, "unconfirmed unknown check must never be classified as finished")
        XCTAssertFalse(unconfirmed.isInProgress, "unconfirmed unknown check with 0 running jobs does not tick an elapsed timer")
        XCTAssertFalse(unconfirmed.isColdUnknown, "fetched unknown check is not in cold initial-fetch state")
        XCTAssertTrue(unconfirmed.isActive, "unconfirmed unknown check stays visible in the active/open section")
        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: unconfirmed), "status unknown")

        let card = TranscriptCiCardModel([unconfirmed])
        XCTAssertEqual(card.active.map(\.id), ["pr:o/r#202"])
        XCTAssertTrue(card.finished.isEmpty, "unconfirmed unknown check must not collapse into finished disclosure")
        XCTAssertEqual(card.counts.finished, 0, "unconfirmed unknown check must not increment finished count")
        XCTAssertEqual(card.counts.checking, 0)
        XCTAssertEqual(card.counts.unknown, 1)
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 UNKNOWN")
    }

    func testQueuedRollupUsesQueuedWordingInsteadOfPending() {
        let queued = TranscriptCiCheck(
            id: "pr:o/r#203", kind: .pullRequest, repo: "o/r", pullRequest: 203,
            title: "Queued PR", status: .queued, passed: 0, failed: 0, running: 2, total: 2, updatedMs: 1_000
        )
        XCTAssertTrue(queued.isInProgress)
        XCTAssertTrue(queued.isActive)
        XCTAssertFalse(queued.isFinished)
        XCTAssertEqual(TranscriptCiCheckPresentation.countsSummary(for: queued), "2 queued")
        XCTAssertEqual(TranscriptCiCheckPresentation.sheetStatusSummary(for: live(queued)), "Queued · 2 queued")
        XCTAssertEqual(TranscriptCiCheckPresentation.rowSubtitle(for: queued), "Queued PR · 2 queued")

        let running = TranscriptCiCheck(
            id: "pr:o/r#204", kind: .pullRequest, repo: "o/r", pullRequest: 204,
            status: .running, passed: 1, failed: 0, running: 2, total: 3, updatedMs: 1_000
        )
        XCTAssertEqual(TranscriptCiCheckPresentation.countsSummary(for: running), "2 pending · 1/3 passed")
    }

    func testUnknownRollupWithRetainedRunningJobsStopsLiveTimersAndMarksLastKnown() {
        let stale = TranscriptCiCheck(
            id: "pr:o/r#205", kind: .pullRequest, repo: "o/r", pullRequest: 205,
            title: "Rate-limited PR", status: .unknown,
            passed: 1, failed: 1, running: 2, skipped: 0, total: 4,
            updatedMs: 1_000, fetchedMs: 900, rateLimited: true,
            jobs: [
                TranscriptCiJob(name: "cargo test", status: .running, startedMs: 1_000,
                                url: "https://github.com/o/r/actions/runs/1/job/1"),
                TranscriptCiJob(name: "clippy", status: .passed, conclusion: "success",
                                startedMs: 1_000, completedMs: 16_000,
                                url: "https://github.com/o/r/actions/runs/1/job/2"),
            ]
        )
        XCTAssertTrue(stale.isUnconfirmed)
        XCTAssertFalse(stale.isInProgress, "stale unknown rollup must stop check-level live elapsed timers even with retained running > 0")
        XCTAssertFalse(stale.isFinished, "stale unknown rollup must not collapse into finished")
        XCTAssertTrue(stale.isActive, "stale unknown rollup remains visible in active section and keeps polling")
        XCTAssertEqual(stale.tone, .idle, "stale unknown rollup must not show live working or confirmed failed dot")

        let card = TranscriptCiCardModel([stale])
        XCTAssertEqual(card.active.map(\.id), ["pr:o/r#205"])
        XCTAssertTrue(card.finished.isEmpty)
        XCTAssertEqual(card.counts.unknown, 1)
        XCTAssertEqual(card.counts.running, 0)
        XCTAssertEqual(card.counts.failing, 0)
        XCTAssertEqual(card.counts.finished, 0)
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 UNKNOWN")

        XCTAssertEqual(
            TranscriptCiCheckPresentation.rowSubtitle(for: stale),
            "Rate-limited PR · last known: 1 failed · 2 pending · 1/4 passed · rate limited"
        )
        let resolvedStale = live(stale)
        XCTAssertTrue(resolvedStale.isUnconfirmed)
        XCTAssertFalse(resolvedStale.ticksLiveElapsed)
        XCTAssertEqual(resolvedStale.tone, .idle)
        XCTAssertEqual(
            TranscriptCiCheckPresentation.sheetStatusSummary(for: resolvedStale),
            "Status unknown · last known: 1 failed · 2 pending · 1/4 passed"
        )
        XCTAssertEqual(TranscriptCiCheckPresentation.sheetJobsHeader(for: resolvedStale, rowCount: 2), "LAST-KNOWN CHECKS · 2")

        let rows = TranscriptCiJobRow.rows(for: resolvedStale)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows[0].isStale)
        XCTAssertFalse(rows[0].ticksLiveElapsed, "retained running job under unknown rollup must stop ticking live timer")
        XCTAssertEqual(rows[0].tone, .idle, "retained running job under unknown rollup must not show active working dot")
        XCTAssertEqual(rows[0].statusLabel, "last known: running")
        XCTAssertNil(rows[0].durationText(nowMs: 60_000), "retained running job under unknown rollup must not advance duration")
        XCTAssertEqual(rows[0].subtitle(nowMs: 60_000), "last known: running")

        XCTAssertTrue(rows[1].isStale)
        XCTAssertFalse(rows[1].ticksLiveElapsed)
        XCTAssertEqual(rows[1].durationText(nowMs: 60_000), "15 s", "completed job keeps recorded historical duration")
        XCTAssertEqual(rows[1].subtitle(nowMs: 60_000), "passed · 15 s")
    }

    func testF3JobRowIDsNeverCollideWithNamesAndSurviveStatusReordering() {
        let collidingNames = [
            TranscriptCiJob(name: "test", status: .failed),
            TranscriptCiJob(name: "test", status: .running),
            TranscriptCiJob(name: "test#2", status: .passed),
            TranscriptCiJob(name: "name:0:test", status: .passed),
            TranscriptCiJob(name: "url:0:https://github.com/o/r/actions/runs/1/job/10", status: .passed),
            TranscriptCiJob(name: "real-url", status: .passed, url: "https://github.com/o/r/actions/runs/1/job/10"),
        ]
        let nameRows = TranscriptCiJobRow.rows(for: liveJobs(collidingNames))
        XCTAssertEqual(Set(nameRows.map(\.id)).count, collidingNames.count,
                       "structured row IDs must never collide across [test, test, test#2] or prefixed names")
        XCTAssertEqual(nameRows[0].id, "name:4:test:0")
        XCTAssertEqual(nameRows[1].id, "name:4:test:1")
        XCTAssertEqual(nameRows[2].id, "name:6:test#2:0")

        // Length-prefixed encoding must remain injective across adversarial colon/digit splits and UTF-8.
        let adversarialRows = TranscriptCiJobRow.rows(for: liveJobs([
            TranscriptCiJob(name: "c", status: .running, url: "a:1:b"),
            TranscriptCiJob(name: "1:b:c", status: .running, url: "a"),
            TranscriptCiJob(name: "🚀", status: .running, url: "https://github.com/o/r/runs/1"),
            TranscriptCiJob(name: "url:1:a:1:b:0", status: .passed),
            TranscriptCiJob(name: "test:0", status: .passed),
            TranscriptCiJob(name: "test", status: .passed),
        ]))
        XCTAssertEqual(Set(adversarialRows.map(\.id)).count, 6,
                       "length-prefixed row IDs must be strictly injective across colons, digits, prefixes, and UTF-8")

        // Duplicate URLs plus a URL with `#2` fragment must also never collide.
        let baseURL = "https://github.com/o/r/actions/runs/1/job/10"
        let duplicateURLRows = TranscriptCiJobRow.rows(for: liveJobs([
            TranscriptCiJob(name: "a", status: .failed, url: baseURL),
            TranscriptCiJob(name: "b", status: .running, url: baseURL),
            TranscriptCiJob(name: "c", status: .passed, url: "\(baseURL)#2"),
            TranscriptCiJob(name: "a", status: .passed, url: baseURL),
        ]))
        XCTAssertEqual(Set(duplicateURLRows.map(\.id)).count, 4,
                       "structured URL+name row IDs must never collide even with duplicate (url, name) or #2 fragments")

        let urlA = "https://github.com/o/r/actions/runs/1/job/10"
        let urlB = "https://github.com/o/r/actions/runs/1/job/20"
        let beforeReorder = TranscriptCiJobRow.rows(for: liveJobs([
            TranscriptCiJob(name: "test", status: .failed, url: urlA),
            TranscriptCiJob(name: "test", status: .running, url: urlB),
        ]))
        let afterReorder = TranscriptCiJobRow.rows(for: liveJobs([
            TranscriptCiJob(name: "test", status: .failed, url: urlB),
            TranscriptCiJob(name: "test", status: .passed, url: urlA),
        ]))
        let idForA_before = beforeReorder.first { $0.job.url == urlA }?.id
        let idForA_after = afterReorder.first { $0.job.url == urlA }?.id
        let idForB_before = beforeReorder.first { $0.job.url == urlB }?.id
        let idForB_after = afterReorder.first { $0.job.url == urlB }?.id
        XCTAssertNotNil(idForA_before)
        XCTAssertNotNil(idForB_before)
        XCTAssertNotEqual(idForA_before, idForB_before)
        XCTAssertEqual(idForA_before, idForA_after, "job row ID must survive status reordering when URL is present")
        XCTAssertEqual(idForB_before, idForB_after, "job row ID must survive status reordering when URL is present")
    }

    func testOmittedRunningCheckStopsCheckAndJobTimersAndResumesWhenLiveReturns() {
        let runningCheck = TranscriptCiCheck(
            id: "pr:o/r#301", kind: .pullRequest, repo: "o/r", pullRequest: 301,
            title: "Displaced PR", status: .running,
            passed: 1, failed: 0, running: 1, total: 2, updatedMs: 1_000,
            jobs: [
                TranscriptCiJob(name: "cargo test", status: .running, startedMs: 1_000,
                                url: "https://github.com/o/r/actions/runs/1/job/1"),
                TranscriptCiJob(name: "clippy", status: .passed, conclusion: "success",
                                startedMs: 1_000, completedMs: 16_000,
                                url: "https://github.com/o/r/actions/runs/1/job/2"),
            ]
        )

        // While live: both check and unfinished job tick live elapsed time.
        let initialLive = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#301",
                                                                         in: [runningCheck],
                                                                         lastKnown: runningCheck)
        XCTAssertTrue(initialLive.isLive)
        XCTAssertFalse(initialLive.isUnconfirmed)
        XCTAssertFalse(initialLive.isStale)
        XCTAssertTrue(initialLive.ticksLiveElapsed)
        XCTAssertEqual(initialLive.tone, .working)
        XCTAssertEqual(initialLive.summaryText, "Running · 1 pending · 1/2 passed")
        XCTAssertEqual(initialLive.jobsHeader, "CHECKS · 2")
        XCTAssertTrue(initialLive.jobRows[0].ticksLiveElapsed)
        XCTAssertEqual(initialLive.jobRows[0].tone, .working)
        XCTAssertEqual(initialLive.jobRows[0].statusLabel, "running")
        XCTAssertEqual(initialLive.jobRows[0].durationText(nowMs: 60_000), "59 s")

        // When displaced from the daemon's recent list: freeze check & job timers and show last-known state.
        let dropped = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#301",
                                                                     in: [],
                                                                     lastKnown: runningCheck)
        XCTAssertFalse(dropped.isLive)
        XCTAssertTrue(dropped.isUnconfirmed)
        XCTAssertTrue(dropped.isStale)
        XCTAssertFalse(dropped.ticksLiveElapsed, "displaced running check must stop check-level live elapsed timer")
        XCTAssertEqual(dropped.tone, .idle, "displaced running check must downgrade dot tone to neutral")
        XCTAssertEqual(dropped.summaryText, "Last known: running · 1 pending · 1/2 passed")
        XCTAssertEqual(dropped.jobsHeader, "LAST-KNOWN CHECKS · 2")

        let droppedRows = dropped.jobRows
        XCTAssertEqual(droppedRows.count, 2)
        XCTAssertTrue(droppedRows[0].isStale)
        XCTAssertFalse(droppedRows[0].ticksLiveElapsed, "displaced running job must stop live job timer")
        XCTAssertEqual(droppedRows[0].tone, .idle)
        XCTAssertEqual(droppedRows[0].statusLabel, "last known: running")
        XCTAssertNil(droppedRows[0].durationText(nowMs: 60_000), "displaced unfinished job must not advance duration")
        XCTAssertEqual(droppedRows[0].subtitle(nowMs: 60_000), "last known: running")
        XCTAssertTrue(droppedRows[1].isStale)
        XCTAssertFalse(droppedRows[1].ticksLiveElapsed)
        XCTAssertEqual(droppedRows[1].durationText(nowMs: 60_000), "15 s", "completed job keeps historical duration")
        XCTAssertEqual(droppedRows[1].subtitle(nowMs: 60_000), "passed · 15 s")

        // Displaced failing-in-progress and finished checks also downgrade summary & tone to last-known.
        let failingInProgress = TranscriptCiCheck(
            id: "pr:o/r#302", kind: .pullRequest, repo: "o/r", pullRequest: 302,
            status: .failed, passed: 1, failed: 1, running: 1, total: 3, updatedMs: 1_000
        )
        let droppedFailing = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#302", in: [], lastKnown: failingInProgress)
        XCTAssertFalse(droppedFailing.ticksLiveElapsed)
        XCTAssertEqual(droppedFailing.tone, .idle)
        XCTAssertEqual(droppedFailing.summaryText, "Last known: failing · 1 failed · 1 pending · 1/3 passed")

        let passedCheck = TranscriptCiCheck(
            id: "pr:o/r#303", kind: .pullRequest, repo: "o/r", pullRequest: 303,
            status: .passed, passed: 2, total: 2, updatedMs: 1_000
        )
        let droppedPassed = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#303", in: [], lastKnown: passedCheck)
        XCTAssertTrue(droppedPassed.isUnconfirmed)
        XCTAssertFalse(droppedPassed.ticksLiveElapsed)
        XCTAssertEqual(droppedPassed.tone, .idle)
        XCTAssertEqual(droppedPassed.summaryText, "Last known: passed · 2/2 passed")

        // When a confirmed live match returns: resume live timers, wording, and tones immediately.
        let resumed = TranscriptCiCheckPresentation.resolveLiveCheck(id: "pr:o/r#301",
                                                                     in: [runningCheck],
                                                                     lastKnown: runningCheck)
        XCTAssertTrue(resumed.isLive)
        XCTAssertFalse(resumed.isUnconfirmed)
        XCTAssertTrue(resumed.ticksLiveElapsed)
        XCTAssertEqual(resumed.tone, .working)
        XCTAssertEqual(resumed.summaryText, "Running · 1 pending · 1/2 passed")
        XCTAssertEqual(resumed.jobsHeader, "CHECKS · 2")
        XCTAssertTrue(resumed.jobRows[0].ticksLiveElapsed)
        XCTAssertEqual(resumed.jobRows[0].tone, .working)
        XCTAssertEqual(resumed.jobRows[0].statusLabel, "running")
        XCTAssertEqual(resumed.jobRows[0].durationText(nowMs: 60_000), "59 s")
    }

    func testSharedURLJobsKeepRowIDsAcrossReorder() {
        let sharedURL = "https://github.com/o/r/actions/runs/99"
        let before = TranscriptCiJobRow.rows(for: liveJobs([
            TranscriptCiJob(name: "Build", status: .running, url: sharedURL),
            TranscriptCiJob(name: "Integration", status: .failed, url: sharedURL),
        ]))
        let after = TranscriptCiJobRow.rows(for: liveJobs([
            TranscriptCiJob(name: "Integration", status: .failed, url: sharedURL),
            TranscriptCiJob(name: "Build", status: .passed, url: sharedURL),
        ]))
        let buildBefore = before.first { $0.job.name == "Build" }?.id
        let buildAfter = after.first { $0.job.name == "Build" }?.id
        let integrationBefore = before.first { $0.job.name == "Integration" }?.id
        let integrationAfter = after.first { $0.job.name == "Integration" }?.id
        XCTAssertNotNil(buildBefore)
        XCTAssertNotNil(integrationBefore)
        XCTAssertNotEqual(buildBefore, integrationBefore)
        XCTAssertEqual(buildBefore, buildAfter,
                       "Build must keep its row ID after reordering when sharing a run URL")
        XCTAssertEqual(integrationBefore, integrationAfter,
                       "Integration must keep its row ID after reordering when sharing a run URL")
    }

    func testColdUnknownCheckDisplaysCheckingNotStatusUnknown() {
        let cold = TranscriptCiCheck(
            id: "pr:o/r#401", kind: .pullRequest, repo: "o/r", pullRequest: 401,
            title: "Cold PR", status: .unknown, updatedMs: 1_000, fetchedMs: nil
        )
        XCTAssertTrue(cold.isColdUnknown)
        let activeState = cold.displayState(isActivelyChecking: true)
        XCTAssertEqual(activeState, TranscriptCiCheckDisplayState(for: cold, isActivelyChecking: true))
        XCTAssertEqual(activeState.kind, .checking)
        XCTAssertTrue(activeState.isChecking)
        XCTAssertEqual(activeState.tone, .idle)
        XCTAssertEqual(activeState.rowLabel, "Checking…")
        XCTAssertEqual(activeState.sheetHeadline, "Checking…")
        XCTAssertEqual(cold.tone, .idle)
        XCTAssertTrue(cold.isActive)
        XCTAssertFalse(cold.isFinished)
        XCTAssertFalse(cold.isInProgress)
        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: cold, isActivelyChecking: true), "Checking…")
        let activeLive = live(cold, isActivelyChecking: true)
        XCTAssertEqual(activeLive.summaryText, "Checking…")
        XCTAssertEqual(activeLive.jobsHeader, "CHECKS · 0")
        XCTAssertEqual(activeLive.emptyJobsMessage, "Checking GitHub for status…")
        XCTAssertFalse(activeLive.showLastKnownNotice)
        XCTAssertEqual(TranscriptCiCheckPresentation.rowSpokenLabel(for: cold, isActivelyChecking: true),
                       "PR #401 · r, Cold PR, Checking…")
        let activeCard = TranscriptCiCardModel([cold], activeColdIDs: [cold.id])
        XCTAssertEqual(activeCard.headerTitle, "CI CHECKS · 1 CHECKING")
        XCTAssertEqual(activeCard.counts.checking, 1)
        XCTAssertEqual(activeCard.counts.unknown, 0)
        XCTAssertTrue(activeCard.isActivelyChecking(cold))

        // Displaced cold check is no longer live -> falls back to Status unknown + LAST-KNOWN CHECKS
        // even if the caller passes isActivelyChecking: true.
        let displacedCold = TranscriptCiLiveResolution(liveMatch: nil, lastKnown: cold, isActivelyChecking: true)
        XCTAssertFalse(displacedCold.isActivelyChecking)
        XCTAssertEqual(displacedCold.summaryText, "Status unknown")
        XCTAssertEqual(displacedCold.jobsHeader, "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(displacedCold.emptyJobsMessage, "No individual checks reported yet.")

        // Fetched unknown check keeps "Status unknown" even if isActivelyChecking is passed as true.
        let fetchedUnknown = TranscriptCiCheck(
            id: "pr:o/r#402", kind: .pullRequest, repo: "o/r", pullRequest: 402,
            title: "Fetched unknown PR", status: .unknown, updatedMs: 1_000, fetchedMs: 1_050
        )
        XCTAssertFalse(fetchedUnknown.isColdUnknown)
        let fetchedState = fetchedUnknown.displayState(isActivelyChecking: true)
        XCTAssertEqual(fetchedState.kind, .unknown)
        XCTAssertEqual(fetchedState.tone, .idle)
        XCTAssertEqual(fetchedState.rowLabel, "status unknown")
        XCTAssertEqual(fetchedState.sheetHeadline, "Status unknown")
        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: fetchedUnknown, isActivelyChecking: true), "status unknown")
        let fetchedLive = live(fetchedUnknown, isActivelyChecking: true)
        XCTAssertEqual(fetchedLive.summaryText, "Status unknown")
        XCTAssertEqual(fetchedLive.jobsHeader, "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(fetchedLive.emptyJobsMessage, "No individual checks reported yet.")
        XCTAssertEqual(TranscriptCiCardModel([fetchedUnknown], activeColdIDs: [fetchedUnknown.id]).headerTitle, "CI CHECKS · 1 UNKNOWN")

        // Rate-limited cold check with 0 jobs is paused, not actively checking, and never shows waiting copy.
        let rateLimitedCold = TranscriptCiCheck(
            id: "pr:o/r#403", kind: .pullRequest, repo: "o/r", pullRequest: 403,
            status: .unknown, updatedMs: 1_000, fetchedMs: nil, rateLimited: true
        )
        XCTAssertFalse(rateLimitedCold.isColdUnknown)
        XCTAssertEqual(rateLimitedCold.displayState(isActivelyChecking: true).kind, .unknown)
        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: rateLimitedCold, isActivelyChecking: true), "status unknown")
        let rateLimitedLive = live(rateLimitedCold, isActivelyChecking: true)
        XCTAssertEqual(rateLimitedLive.summaryText, "Status unknown")
        XCTAssertEqual(rateLimitedLive.jobsHeader, "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(rateLimitedLive.emptyJobsMessage, "No individual checks reported yet.")
        XCTAssertFalse(rateLimitedLive.showLastKnownNotice)
    }

    func testDisplayStateCoversAllConfirmedStatuses() {
        let cases: [(TranscriptCiCheck, TranscriptCiCheckDisplayState.Kind, TranscriptCiTone, String, String)] = [
            (TranscriptCiCheck(id: "1", kind: .pullRequest, repo: "o/r", status: .queued, running: 1, total: 1),
             .queued, .idle, "queued", "Queued"),
            (TranscriptCiCheck(id: "2", kind: .pullRequest, repo: "o/r", status: .running, running: 1, total: 2),
             .running, .working, "running", "Running"),
            (TranscriptCiCheck(id: "3", kind: .pullRequest, repo: "o/r", status: .failed, failed: 1, running: 1, total: 2),
             .failing, .died, "failing", "Failing"),
            (TranscriptCiCheck(id: "4", kind: .pullRequest, repo: "o/r", status: .passed, passed: 3, total: 3),
             .passed, .done, "passed · 3/3", "Passed"),
            (TranscriptCiCheck(id: "5", kind: .pullRequest, repo: "o/r", status: .failed, failed: 2, total: 3),
             .failed, .died, "failed · 2/3", "Failed"),
            (TranscriptCiCheck(id: "6", kind: .pullRequest, repo: "o/r", status: .cancelled, total: 3),
             .cancelled, .idle, "cancelled", "Cancelled"),
        ]
        for (check, kind, tone, rowLabel, headline) in cases {
            for activelyChecking in [false, true] {
                let state = check.displayState(isActivelyChecking: activelyChecking)
                XCTAssertEqual(state.kind, kind, "unexpected kind for \(check.id)")
                XCTAssertEqual(state.tone, tone, "unexpected tone for \(check.id)")
                XCTAssertEqual(state.rowLabel, rowLabel, "unexpected rowLabel for \(check.id)")
                XCTAssertEqual(state.sheetHeadline, headline, "unexpected sheetHeadline for \(check.id)")
            }
        }
    }

    func testSettled404WithoutActiveFastPollDisplaysStatusUnknown() {
        let settled404 = TranscriptCiCheck(
            id: "pr:o/r#404", kind: .pullRequest, repo: "o/r", pullRequest: 404,
            title: "Private PR", status: .unknown, updatedMs: 1_000, fetchedMs: nil, rateLimited: false
        )
        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: settled404), "status unknown")
        XCTAssertEqual(TranscriptCiCheckPresentation.sheetStatusSummary(for: live(settled404)), "Status unknown")
        XCTAssertEqual(TranscriptCiCheckPresentation.sheetJobsHeader(for: live(settled404), rowCount: 0), "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(TranscriptCiCardModel([settled404]).headerTitle, "CI CHECKS · 1 UNKNOWN")
    }

    func testSettled404TransitionsFromCheckingToStatusUnknownAfterFastPollsExhaust() {
        var schedule = TranscriptCiColdPollSchedule()
        let settled404 = TranscriptCiCheck(
            id: "pr:o/r#404", kind: .pullRequest, repo: "o/r", pullRequest: 404,
            title: "Private PR", status: .unknown, updatedMs: 1_000, fetchedMs: nil, rateLimited: false
        )

        // Before any live refresh observes it, an untracked cold check is never actively checking.
        XCTAssertFalse(schedule.isActivelyChecking(settled404))
        XCTAssertTrue(schedule.checkingIDs(for: [settled404]).isEmpty)

        // Initial arrival: newly cold -> actively checking ("Checking…") and fast-polled.
        XCTAssertTrue(schedule.recordLiveRefresh(checks: [settled404]))
        XCTAssertTrue(schedule.isActivelyChecking(settled404))
        XCTAssertEqual(schedule.checkingIDs(for: [settled404]), [settled404.id])

        // Walk through all 3 follow-up live refreshes where herdr keeps returning the exact same 404 payload.
        for attempt in 0..<TranscriptCiColdPollSchedule.maxFastAttempts {
            let activeIDs = schedule.checkingIDs(for: [settled404])
            XCTAssertEqual(activeIDs, [settled404.id], "attempt \(attempt) should still be actively checking")
            XCTAssertEqual(settled404.displayState(activeColdIDs: activeIDs).rowLabel, "Checking…")
            XCTAssertEqual(TranscriptCiCardModel([settled404], activeColdIDs: activeIDs).headerTitle, "CI CHECKS · 1 CHECKING")
            let liveBefore = TranscriptCiCheckPresentation.resolveLiveCheck(
                id: settled404.id, in: [settled404], lastKnown: settled404, activeColdIDs: activeIDs
            )
            XCTAssertEqual(liveBefore.summaryText, "Checking…")
            XCTAssertEqual(liveBefore.jobsHeader, "CHECKS · 0")
            XCTAssertEqual(liveBefore.emptyJobsMessage, "Checking GitHub for status…")

            let decision = schedule.nextPoll(for: [settled404])
            XCTAssertEqual(decision, .fastCold(delayMs: TranscriptCiColdPollSchedule.fastIntervalMs, coldIDs: [settled404.id]))
            XCTAssertFalse(schedule.recordLiveRefresh(checks: [settled404]))
        }

        // After the 3rd follow-up refresh completes with the exact same payload, immediately transitions to Status unknown!
        XCTAssertFalse(schedule.isActivelyChecking(settled404))
        let exhaustedIDs = schedule.checkingIDs(for: [settled404])
        XCTAssertTrue(exhaustedIDs.isEmpty)
        XCTAssertEqual(schedule.nextPoll(for: [settled404]),
                       .normalActive(delayMs: TranscriptCiColdPollSchedule.normalActiveIntervalMs))

        XCTAssertEqual(settled404.displayState(activeColdIDs: exhaustedIDs).kind, .unknown)
        XCTAssertEqual(settled404.displayState(activeColdIDs: exhaustedIDs).rowLabel, "status unknown")
        XCTAssertEqual(settled404.displayState(activeColdIDs: exhaustedIDs).sheetHeadline, "Status unknown")
        XCTAssertEqual(TranscriptCiCardModel([settled404], activeColdIDs: exhaustedIDs).headerTitle, "CI CHECKS · 1 UNKNOWN")
        XCTAssertEqual(TranscriptCiCheckPresentation.rowSpokenLabel(for: settled404, isActivelyChecking: false),
                       "PR #404 · r, Private PR, status unknown")
        let liveAfter = TranscriptCiCheckPresentation.resolveLiveCheck(
            id: settled404.id, in: [settled404], lastKnown: settled404, activeColdIDs: exhaustedIDs
        )
        XCTAssertFalse(liveAfter.isActivelyChecking)
        XCTAssertEqual(liveAfter.summaryText, "Status unknown")
        XCTAssertEqual(liveAfter.jobsHeader, "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(liveAfter.emptyJobsMessage, "No individual checks reported yet.")
    }

    func testWorkingChatNonFastColdLiveRefreshesSettle404FromCheckingToStatusUnknown() {
        var schedule = TranscriptCiColdPollSchedule()
        let settled404 = TranscriptCiCheck(
            id: "pr:o/r#404", kind: .pullRequest, repo: "o/r", pullRequest: 404,
            title: "Private PR", status: .unknown, updatedMs: 1_000, fetchedMs: nil, rateLimited: false
        )

        // Initial observation while agent is working -> actively checking ("Checking…", 1 CHECKING).
        XCTAssertTrue(schedule.recordLiveRefresh(checks: [settled404]))
        XCTAssertEqual(schedule.attempts(for: settled404.id), 0)
        XCTAssertTrue(schedule.isActivelyChecking(settled404))
        let initialCard = TranscriptCiCardModel([settled404], activeColdIDs: schedule.checkingIDs(for: [settled404]))
        XCTAssertEqual(initialCard.headerTitle, "CI CHECKS · 1 CHECKING")
        XCTAssertEqual(initialCard.accessibilityHeaderLabel, "CI checks, 1 checking")

        // 3 subsequent live refreshes driven by working/SSE cadence (no .fastCold decision needed).
        for expected in 1...TranscriptCiColdPollSchedule.maxFastAttempts {
            XCTAssertFalse(schedule.recordLiveRefresh(checks: [settled404]))
            XCTAssertEqual(schedule.attempts(for: settled404.id), expected)
        }

        let activeIDs = schedule.checkingIDs(for: [settled404])
        XCTAssertFalse(schedule.isActivelyChecking(settled404),
                       "settled 404 must exit Checking… after 3 live refreshes even during working/SSE polling")
        XCTAssertTrue(activeIDs.isEmpty)
        XCTAssertEqual(settled404.displayState(activeColdIDs: activeIDs).rowLabel, "status unknown")
        XCTAssertEqual(settled404.displayState(activeColdIDs: activeIDs).sheetHeadline, "Status unknown")
        let card = TranscriptCiCardModel([settled404], activeColdIDs: activeIDs)
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 UNKNOWN")
        XCTAssertEqual(card.accessibilityHeaderLabel, "CI checks, 1 unknown")
        XCTAssertEqual(card.counts.checking, 0)
        XCTAssertEqual(card.counts.unknown, 1)
    }

    @MainActor
    func testTranscriptStoreWorkingChatLiveRefreshesExhaustSettled404WithoutRedraws() async {
        let cold404JSON = #"{"id":"pr:o/r#404","kind":"pull_request","repo":"o/r","pull_request":404,"title":"Private PR","status":"unknown","passed":0,"failed":0,"running":0,"skipped":0,"total":0,"updated_ms":1000}"#
        let workingJSON = #"{"detail":"running tests"}"#
        let entry1 = #"{"id":"r1","ts_ms":1,"kind":"reply","text":"working","final":false}"#

        func pageJSON(sessionID: String, entries: String = "", after: String = "a1") -> String {
            #"{"id":"x","result":{"type":"agent_transcript","session_id":"\#(sessionID)","entries":[\#(entries)],"before":null,"after":"\#(after)","working":\#(workingJSON),"ci_checks":[\#(cold404JSON)]}}"#
        }

        var round = 0
        let transport = ScriptedCiTransport { _ in
            defer { round += 1 }
            switch round {
            case 0: return pageJSON(sessionID: "sess-1", entries: entry1)
            case 1: throw URLError(.networkConnectionLost)
            case 2, 3, 4, 5: return pageJSON(sessionID: "sess-1")
            default: return pageJSON(sessionID: "sess-2", entries: entry1, after: "a2")
            }
        }
        let client = HerdrClient(transport: transport)
        let store = TranscriptStore(target: "agent")

        var schedule = TranscriptCiColdPollSchedule()
        var trackedSessionID: String?
        var activeColdIDs: Set<String> = []
        var liveRefreshCount = 0
        var onChangeCount = 0

        store.onChange = { onChangeCount += 1 }
        store.onLiveRefresh = {
            liveRefreshCount += 1
            if let next = store.sessionID {
                if let prev = trackedSessionID, prev != next {
                    schedule.reset()
                }
                trackedSessionID = next
            }
            schedule.recordLiveRefresh(checks: store.ciChecks)
            activeColdIDs = schedule.checkingIDs(for: store.ciChecks)
        }

        // Disk cache paint must NOT trigger onLiveRefresh or consume an attempt.
        let cachedCheck = TranscriptCiCheck(
            id: "pr:o/r#404", kind: .pullRequest, repo: "o/r", pullRequest: 404,
            title: "Private PR", status: .unknown, updatedMs: 1_000, fetchedMs: nil
        )
        store.showCached(AgentTranscriptPage(sessionID: "sess-1", entries: [], after: "a0", ciChecks: [cachedCheck]))
        XCTAssertEqual(liveRefreshCount, 0, "showCached must not fire onLiveRefresh")
        XCTAssertTrue(activeColdIDs.isEmpty, "cached disk snapshot must not falsely enter active Checking…")

        // Round 0: initial live refresh while working -> enters Checking… at 0 follow-up attempts.
        await store.refresh(client: client)
        XCTAssertTrue(store.isWorking)
        XCTAssertEqual(liveRefreshCount, 1)
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), 0)
        XCTAssertEqual(activeColdIDs, ["pr:o/r#404"])
        XCTAssertEqual(TranscriptCiCardModel(store.ciChecks, activeColdIDs: activeColdIDs).headerTitle,
                       "CI CHECKS · 1 CHECKING")

        // Round 1: transient network failure -> must NOT fire onLiveRefresh or consume an attempt.
        await store.refresh(client: client)
        XCTAssertNotNil(store.lastError)
        XCTAssertEqual(liveRefreshCount, 1, "failed refresh must not fire onLiveRefresh")
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), 0)
        XCTAssertEqual(activeColdIDs, ["pr:o/r#404"])

        // Round 2: recovery live after-poll (clears lastError -> 1 onChange, attempt 0 -> 1).
        await store.refresh(client: client)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(liveRefreshCount, 2)
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), 1)
        XCTAssertEqual(activeColdIDs, ["pr:o/r#404"])

        // Rounds 3 & 4: identical unchanged live after-polls while working -> onChange is suppressed
        // (zero redundant chat redraws), yet onLiveRefresh still fires and settles 404 to Status unknown.
        onChangeCount = 0
        await store.refresh(client: client)
        XCTAssertEqual(onChangeCount, 0, "unchanged live after-poll must not trigger redundant store onChange")
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), 2)
        XCTAssertEqual(activeColdIDs, ["pr:o/r#404"])

        await store.refresh(client: client)
        XCTAssertEqual(onChangeCount, 0, "unchanged live after-poll must not trigger redundant store onChange")
        XCTAssertTrue(store.isWorking, "agent is still working when settled 404 exits Checking…")
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), TranscriptCiColdPollSchedule.maxFastAttempts)
        XCTAssertTrue(activeColdIDs.isEmpty)

        let settledCard = TranscriptCiCardModel(store.ciChecks, activeColdIDs: activeColdIDs)
        XCTAssertEqual(settledCard.headerTitle, "CI CHECKS · 1 UNKNOWN")
        XCTAssertEqual(settledCard.accessibilityHeaderLabel, "CI checks, 1 unknown")
        XCTAssertEqual(settledCard.counts.checking, 0)
        XCTAssertEqual(settledCard.counts.unknown, 1)
        XCTAssertEqual(settledCard.displayState(for: store.ciChecks[0]).rowLabel, "status unknown")
        let settledSheet = TranscriptCiCheckPresentation.resolveLiveCheck(
            id: "pr:o/r#404", in: store.ciChecks, lastKnown: store.ciChecks[0], activeColdIDs: activeColdIDs
        )
        XCTAssertEqual(settledSheet.summaryText, "Status unknown")
        XCTAssertEqual(settledSheet.jobsHeader, "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(settledSheet.emptyJobsMessage, "No individual checks reported yet.")

        // Round 5: same-session manual/poll refresh preserves exhaustion (never flips back to Checking…).
        await store.refresh(client: client)
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), TranscriptCiColdPollSchedule.maxFastAttempts)
        XCTAssertTrue(activeColdIDs.isEmpty)

        // Round 6: server session rolls over to sess-2 -> resets schedule and gets fresh Checking… attempts.
        await store.refresh(client: client)
        XCTAssertEqual(store.sessionID, "sess-2")
        XCTAssertEqual(schedule.attempts(for: "pr:o/r#404"), 0)
        XCTAssertEqual(activeColdIDs, ["pr:o/r#404"])
        XCTAssertEqual(TranscriptCiCardModel(store.ciChecks, activeColdIDs: activeColdIDs).headerTitle,
                       "CI CHECKS · 1 CHECKING")
    }

    func testNewColdCheckGetsCheckingWhileEarlierSettled404StaysUnknown() {
        var schedule = TranscriptCiColdPollSchedule()
        let settled404 = TranscriptCiCheck(
            id: "pr:o/r#404", kind: .pullRequest, repo: "o/r", pullRequest: 404,
            title: "Private PR", status: .unknown, updatedMs: 1_000, fetchedMs: nil
        )
        let freshCold = TranscriptCiCheck(
            id: "pr:o/r#405", kind: .pullRequest, repo: "o/r", pullRequest: 405,
            title: "New Public PR", status: .unknown, updatedMs: 2_000, fetchedMs: nil
        )

        // Exhaust settled404 first (initial live observation + 3 follow-up live refreshes).
        XCTAssertTrue(schedule.recordLiveRefresh(checks: [settled404]))
        for _ in 0..<TranscriptCiColdPollSchedule.maxFastAttempts {
            XCTAssertFalse(schedule.recordLiveRefresh(checks: [settled404]))
        }
        XCTAssertTrue(schedule.checkingIDs(for: [settled404]).isEmpty)

        // Now freshCold arrives alongside settled404.
        XCTAssertTrue(schedule.recordLiveRefresh(checks: [settled404, freshCold]),
                      "a genuinely new cold check ID must wake a slower sleeping poll")
        let activeIDs = schedule.checkingIDs(for: [settled404, freshCold])
        XCTAssertEqual(activeIDs, [freshCold.id], "only the new cold check should be actively checking")
        XCTAssertFalse(schedule.isActivelyChecking(settled404))
        XCTAssertTrue(schedule.isActivelyChecking(freshCold))
        XCTAssertEqual(schedule.nextPoll(for: [settled404, freshCold]),
                       .fastCold(delayMs: TranscriptCiColdPollSchedule.fastIntervalMs, coldIDs: [freshCold.id]))

        let card = TranscriptCiCardModel([settled404, freshCold], activeColdIDs: activeIDs)
        XCTAssertEqual(card.headerTitle, "CI CHECKS · 1 CHECKING · 1 UNKNOWN")
        XCTAssertFalse(card.isActivelyChecking(settled404))
        XCTAssertTrue(card.isActivelyChecking(freshCold))
        XCTAssertEqual(card.displayState(for: settled404).rowLabel, "status unknown")
        XCTAssertEqual(card.displayState(for: freshCold).rowLabel, "Checking…")

        let sheet404 = TranscriptCiCheckPresentation.resolveLiveCheck(
            id: settled404.id, in: [settled404, freshCold], lastKnown: settled404, activeColdIDs: activeIDs
        )
        let sheet405 = TranscriptCiCheckPresentation.resolveLiveCheck(
            id: freshCold.id, in: [settled404, freshCold], lastKnown: freshCold, activeColdIDs: activeIDs
        )
        XCTAssertEqual(sheet404.summaryText, "Status unknown")
        XCTAssertEqual(sheet404.jobsHeader, "LAST-KNOWN CHECKS · 0")
        XCTAssertEqual(sheet404.emptyJobsMessage, "No individual checks reported yet.")
        XCTAssertEqual(sheet405.summaryText, "Checking…")
        XCTAssertEqual(sheet405.jobsHeader, "CHECKS · 0")
        XCTAssertEqual(sheet405.emptyJobsMessage, "Checking GitHub for status…")
    }

    func testCanceledFastSleepDoesNotConsumeAttemptAndSameSessionReloadPreservesExhaustion() {
        var schedule = TranscriptCiColdPollSchedule()
        let coldA = TranscriptCiCheck(
            id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1,
            status: .unknown, updatedMs: 1_000, fetchedMs: nil
        )
        let runningA = TranscriptCiCheck(
            id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1,
            status: .running, running: 1, total: 1, updatedMs: 1_000, fetchedMs: 2_000
        )
        let fetchedUnknownA = TranscriptCiCheck(
            id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1,
            status: .unknown, updatedMs: 1_000, fetchedMs: 2_000
        )
        let passedA = TranscriptCiCheck(
            id: "pr:o/r#1", kind: .pullRequest, repo: "o/r", pullRequest: 1,
            status: .passed, passed: 1, total: 1, updatedMs: 1_000, fetchedMs: 3_000
        )
        let rateLimitedCold = TranscriptCiCheck(
            id: "pr:o/r#3", kind: .pullRequest, repo: "o/r", pullRequest: 3,
            status: .unknown, updatedMs: 1_000, fetchedMs: nil, rateLimited: true
        )

        // Initial cold open wakes once.
        XCTAssertTrue(schedule.recordLiveRefresh(checks: [coldA]))

        // Canceled / superseded sleeps call nextPoll(for:) without running a refresh -> 0 attempts burned.
        for _ in 0..<5 {
            XCTAssertEqual(schedule.nextPoll(for: [coldA]),
                           .fastCold(delayMs: TranscriptCiColdPollSchedule.fastIntervalMs, coldIDs: [coldA.id]))
            XCTAssertEqual(schedule.attempts(for: coldA.id), 0)
            XCTAssertTrue(schedule.isActivelyChecking(coldA))
        }

        // Exhaust all 3 follow-up live refreshes.
        for expected in 1...TranscriptCiColdPollSchedule.maxFastAttempts {
            XCTAssertFalse(schedule.recordLiveRefresh(checks: [coldA]))
            XCTAssertEqual(schedule.attempts(for: coldA.id), expected)
        }
        XCTAssertFalse(schedule.isActivelyChecking(coldA))
        XCTAssertEqual(schedule.nextPoll(for: [coldA]),
                       .normalActive(delayMs: TranscriptCiColdPollSchedule.normalActiveIntervalMs))

        // Same-session reload / manual refresh does NOT replenish exhausted IDs.
        XCTAssertFalse(schedule.recordLiveRefresh(checks: [coldA]), "same-session refresh must not re-wake exhausted cold ID")
        XCTAssertEqual(schedule.attempts(for: coldA.id), TranscriptCiColdPollSchedule.maxFastAttempts)
        XCTAssertFalse(schedule.isActivelyChecking(coldA))
        XCTAssertTrue(schedule.checkingIDs(for: [coldA]).isEmpty)

        // Switching to a new agent/session calls reset() -> replenishes fresh fast attempts.
        schedule.reset()
        XCTAssertEqual(schedule.attempts(for: coldA.id), 0)
        XCTAssertFalse(schedule.isActivelyChecking(coldA), "must remain untracked until a live refresh observes it")
        XCTAssertTrue(schedule.recordLiveRefresh(checks: [coldA]))
        XCTAssertTrue(schedule.isActivelyChecking(coldA))
        XCTAssertEqual(schedule.nextPoll(for: [coldA]),
                       .fastCold(delayMs: TranscriptCiColdPollSchedule.fastIntervalMs, coldIDs: [coldA.id]))

        // Once fetchedMs != nil (running or fetched unknown), immediately returns to normal 10s cadence.
        XCTAssertFalse(schedule.recordLiveRefresh(checks: [runningA]))
        XCTAssertEqual(schedule.nextPoll(for: [runningA]),
                       .normalActive(delayMs: TranscriptCiColdPollSchedule.normalActiveIntervalMs))

        XCTAssertFalse(schedule.recordLiveRefresh(checks: [fetchedUnknownA]))
        XCTAssertEqual(schedule.nextPoll(for: [fetchedUnknownA]),
                       .normalActive(delayMs: TranscriptCiColdPollSchedule.normalActiveIntervalMs))

        // Once finished, returns idle (nil delay -> ChatModel uses 30s idle backstop).
        XCTAssertFalse(schedule.recordLiveRefresh(checks: [passedA]))
        let idleDecision = schedule.nextPoll(for: [passedA])
        XCTAssertEqual(idleDecision, .idle)
        XCTAssertNil(idleDecision.delayMs)

        // Rate-limited cold check does not fast-poll and is never actively checking.
        XCTAssertFalse(schedule.recordLiveRefresh(checks: [rateLimitedCold]))
        XCTAssertFalse(schedule.isActivelyChecking(rateLimitedCold))
        XCTAssertEqual(schedule.nextPoll(for: [rateLimitedCold]),
                       .normalActive(delayMs: TranscriptCiColdPollSchedule.normalActiveIntervalMs))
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
            "https://github.com/owner/repo/actions/runs/42/job/7#2",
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
        let jobNames = [
            "build", "test", "test#2", "lint", "e2e", "🚀 deploy", "",
            "name:0:test", "url:0:https://github.com/owner/repo/pull/12", "a:b#3",
        ]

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
                if rng.next() % 2 == 0 { check["fetched_ms"] = rng.next() % 2_000_000_000_000 }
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
            XCTAssertTrue(card.active.allSatisfy(\.isActive))
            XCTAssertTrue(card.finished.allSatisfy(\.isFinished))
            XCTAssertTrue(card.finished.allSatisfy { $0.running == 0 && $0.status != .unknown },
                          "finished section must contain only confirmed terminal targets with 0 pending jobs")
            XCTAssertTrue(card.headerTitle.hasPrefix("CI CHECKS · "))

            let nowMs: UInt64 = 1_750_000_000_000
            for check in checks {
                let liveRes = live(check)
                let droppedRes = TranscriptCiLiveResolution(liveMatch: nil, lastKnown: check)

                XCTAssertFalse(TranscriptCiCheckPresentation.rowTitle(for: check).isEmpty)
                XCTAssertFalse(TranscriptCiCheckPresentation.finishedOutcome(for: check).isEmpty)
                XCTAssertFalse(TranscriptCiCheckPresentation.activeElapsedText(for: check, nowMs: nowMs).isEmpty)
                XCTAssertFalse(TranscriptCiCheckPresentation.rowActiveTrailingText(for: check, nowMs: nowMs).isEmpty)
                XCTAssertFalse(liveRes.summaryText.isEmpty)
                XCTAssertFalse(droppedRes.summaryText.isEmpty)
                XCTAssertTrue(droppedRes.isUnconfirmed)
                XCTAssertTrue(droppedRes.isStale)
                XCTAssertFalse(droppedRes.ticksLiveElapsed, "displaced check must never tick live elapsed timer")
                XCTAssertEqual(droppedRes.tone, .idle, "displaced check must always use neutral tone")
                XCTAssertTrue(droppedRes.jobsHeader.hasPrefix("LAST-KNOWN CHECKS · "))
                if let summary = TranscriptCiCheckPresentation.countsSummary(for: check) {
                    XCTAssertFalse(summary.contains("running"), "aggregate countsSummary must never use 'running'")
                    if check.running > 0 {
                        if check.status == .queued {
                            XCTAssertTrue(summary.contains("\(check.running) queued"))
                            XCTAssertFalse(summary.contains("pending"))
                        } else {
                            XCTAssertTrue(summary.contains("\(check.running) pending"))
                        }
                    }
                }
                if check.status == .unknown {
                    XCTAssertTrue(check.isUnconfirmed)
                    XCTAssertFalse(check.isInProgress)
                    XCTAssertFalse(check.isFinished)
                    XCTAssertTrue(check.isActive)
                    XCTAssertEqual(check.tone, .idle)
                    XCTAssertEqual(check.displayState(isActivelyChecking: false).tone, .idle)
                    XCTAssertEqual(check.displayState(isActivelyChecking: true).tone, .idle)
                    // Exhausted / non-actively-checking unknown ALWAYS displays Status unknown (including settled 404).
                    XCTAssertEqual(check.displayState(isActivelyChecking: false).kind, .unknown)
                    XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: check, isActivelyChecking: false), "status unknown")
                    XCTAssertTrue(liveRes.summaryText.hasPrefix("Status unknown"))

                    let activeLiveRes = live(check, isActivelyChecking: true)
                    if check.fetchedMs == nil && !check.rateLimited {
                        XCTAssertTrue(check.isColdUnknown)
                        XCTAssertEqual(check.displayState(isActivelyChecking: true).kind, .checking)
                        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: check, isActivelyChecking: true), "Checking…")
                        XCTAssertTrue(activeLiveRes.summaryText.hasPrefix("Checking…"))
                    } else {
                        XCTAssertFalse(check.isColdUnknown)
                        XCTAssertEqual(check.displayState(isActivelyChecking: true).kind, .unknown)
                        XCTAssertEqual(TranscriptCiCheckPresentation.finishedOutcome(for: check, isActivelyChecking: true), "status unknown")
                        XCTAssertTrue(activeLiveRes.summaryText.hasPrefix("Status unknown"))
                    }
                }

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

                let rows = liveRes.jobRows
                XCTAssertEqual(rows.count, check.jobs.count)
                XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "job row IDs must always be unique")
                if check.isUnconfirmed {
                    XCTAssertTrue(rows.allSatisfy { !$0.ticksLiveElapsed },
                                  "stale/unconfirmed checks must never tick live job timers")
                }

                let droppedRows = droppedRes.jobRows
                XCTAssertEqual(droppedRows.count, check.jobs.count)
                XCTAssertTrue(droppedRows.allSatisfy { $0.isStale && !$0.ticksLiveElapsed },
                              "displaced checks must mark all job rows stale and stop all live job timers")
                for dRow in droppedRows where dRow.job.status.isActive && dRow.job.completedMs == nil {
                    XCTAssertNil(dRow.durationText(nowMs: nowMs),
                                 "displaced unfinished job must never compute live elapsed duration")
                    XCTAssertEqual(dRow.tone, .idle)
                    XCTAssertTrue(dRow.statusLabel.hasPrefix("last known: "))
                }

                // Reversing jobs must preserve IDs for every job whose (trimmedURL, name) key is unique
                // (including distinct jobs that share the exact same run URL).
                struct Key: Hashable { let url: String; let name: String }
                let keys: [Key] = check.jobs.map {
                    Key(url: $0.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", name: $0.name)
                }
                var keyFreq: [Key: Int] = [:]
                for k in keys { keyFreq[k, default: 0] += 1 }
                let uniqueKeys = Set(keyFreq.filter { $0.value == 1 }.keys)
                if !uniqueKeys.isEmpty {
                    let reversedRows = TranscriptCiJobRow.rows(for: liveJobs(Array(check.jobs.reversed()), status: check.status))
                    for k in uniqueKeys {
                        let beforeID = rows.first {
                            ($0.job.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == k.url && $0.job.name == k.name
                        }?.id
                        let afterID = reversedRows.first {
                            ($0.job.url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") == k.url && $0.job.name == k.name
                        }?.id
                        XCTAssertEqual(beforeID, afterID, "unique (url, name) job ID must be stable across reordering")
                    }
                }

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
    private let responder: ([String: Any]) throws -> String

    init(_ responder: @escaping ([String: Any]) throws -> String) {
        self.responder = responder
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        let obj = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
        let params = obj["params"] as? [String: Any] ?? [:]
        return try lock.withLock { try responder(params) }
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
