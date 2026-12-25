import Foundation
import XCTest
@testable import HerdrKit

final class AgentHibernationTests: XCTestCase {

    private func decodeAgent(_ json: String) throws -> AgentInfo {
        try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    // MARK: - Decoding

    func testAgentInfoDecodesHibernatedFields() throws {
        let info = try decodeAgent("""
            {"pane_id":"w1:p4","name":"tpow-gpu","agent":"omp","agent_status":"idle","hibernated":true,"hibernated_since_unix_ms":1766121060000}
            """)
        XCTAssertTrue(info.isHibernated)
        XCTAssertEqual(info.hibernated, true)
        XCTAssertEqual(info.hibernatedSinceUnixMs, 1766121060000)
        XCTAssertEqual(info.agentStatus, "idle")
    }

    func testAgentInfoDefaultsNotHibernatedWhenAbsent() throws {
        let info = try decodeAgent("""
            {"pane_id":"w1:p4","name":"tpow-gpu","agent":"omp","agent_status":"idle"}
            """)
        XCTAssertFalse(info.isHibernated)
        XCTAssertNil(info.hibernated)
        XCTAssertNil(info.hibernatedSinceUnixMs)
    }

    func testServerCapabilitiesDecodesPaneHibernation() throws {
        let supported = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"pane_hibernation":true}"#.utf8))
        XCTAssertTrue(supported.paneHibernation)

        let older = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{}"#.utf8))
        XCTAssertFalse(older.paneHibernation)
    }

    func testStatusStreamDecodesHibernationEvents() throws {
        let hibernatedLine = #"{"seq":11,"event":"pane.hibernated","data":{"pane_id":"w1:p4","workspace_id":"w1","agent":"omp","hibernated_since_unix_ms":1766121060000}}"#
        let hibernated = try AgentStatusStreamLine.decode(hibernatedLine)
        XCTAssertEqual(hibernated, .paneHibernated(PaneHibernatedEvent(
            seq: 11, paneID: "w1:p4", workspaceID: "w1", agent: "omp",
            hibernatedSinceUnixMs: 1766121060000)))
        XCTAssertFalse(hibernated.requiresRosterReload)

        let wokeLine = #"{"seq":12,"event":"pane.woke","data":{"pane_id":"w1:p4","workspace_id":"w1","agent":"omp"}}"#
        let woke = try AgentStatusStreamLine.decode(wokeLine)
        XCTAssertEqual(woke, .paneWoke(PaneWokeEvent(
            seq: 12, paneID: "w1:p4", workspaceID: "w1", agent: "omp")))
        XCTAssertFalse(woke.requiresRosterReload)

        let failedLine = #"{"seq":13,"event":"pane.wake_failed","data":{"pane_id":"w1:p4","workspace_id":"w1","agent":"omp","error":"timed out waiting for omp","attempts":3}}"#
        let failed = try AgentStatusStreamLine.decode(failedLine)
        XCTAssertEqual(failed, .paneWakeFailed(PaneWakeFailedEvent(
            seq: 13, paneID: "w1:p4", workspaceID: "w1", agent: "omp",
            error: "timed out waiting for omp", attempts: 3)))
        XCTAssertFalse(failed.requiresRosterReload)
    }

    func testAgentInfoAppliesHibernationLiveUpdates() throws {
        let base = try decodeAgent(#"{"pane_id":"w1:p4","name":"tpow-gpu","agent":"omp","agent_status":"idle"}"#)
        let now = Date(timeIntervalSince1970: 1_766_125_000)

        let sleeping = base.applying(
            .hibernated(PaneHibernatedEvent(
                seq: 1, paneID: "w1:p4", workspaceID: "w1", agent: "omp",
                hibernatedSinceUnixMs: 1_766_121_060_000)),
            receivedAt: now)
        XCTAssertTrue(sleeping.isHibernated)
        XCTAssertEqual(sleeping.hibernatedSinceUnixMs, 1_766_121_060_000)

        let stillSleepingOnFailure = sleeping.applying(
            .wakeFailed(PaneWakeFailedEvent(
                seq: 2, paneID: "w1:p4", error: "pty spawn failed", attempts: 2)),
            receivedAt: now)
        XCTAssertTrue(stillSleepingOnFailure.isHibernated)
        XCTAssertEqual(stillSleepingOnFailure.hibernatedSinceUnixMs, 1_766_121_060_000)

        let awake = stillSleepingOnFailure.applying(
            .woke(PaneWokeEvent(seq: 3, paneID: "w1:p4", workspaceID: "w1", agent: "omp")),
            receivedAt: now)
        XCTAssertFalse(awake.isHibernated)
        XCTAssertNil(awake.hibernatedSinceUnixMs)
    }

    // MARK: - State transitions (sleeping -> waking -> awake / failed)

    func testWakePhaseTransitionsSleepingWakingAwake() throws {
        let sleepingInfo = try decodeAgent("""
            {"pane_id":"w1:p4","name":"tpow-gpu","agent":"omp","agent_status":"idle","hibernated":true,"hibernated_since_unix_ms":1766121060000}
            """)
        let awakeInfo = try decodeAgent("""
            {"pane_id":"w1:p4","name":"tpow-gpu","agent":"omp","agent_status":"idle"}
            """)

        var phase = AgentWakePhase.awake
        phase = phase.applying(info: sleepingInfo)
        XCTAssertEqual(phase, .sleeping(sinceUnixMs: 1766121060000))

        phase = phase.beginningWake()
        XCTAssertEqual(phase, .waking(sinceUnixMs: 1766121060000))

        // A poll while wake is in flight still seeing hibernated=true must not revert to sleeping.
        phase = phase.applying(info: sleepingInfo)
        XCTAssertEqual(phase, .waking(sinceUnixMs: 1766121060000))

        // Server reports awake (via agent.list or pane.woke).
        phase = phase.applying(info: awakeInfo)
        XCTAssertEqual(phase, .awake)
    }

    func testWakePhaseTransitionsSleepingWakingFailedRetryAwake() throws {
        var tracker = AgentWakeTracker()
        let since: UInt64 = 1766121060000

        XCTAssertTrue(tracker.apply(.paneHibernated(PaneHibernatedEvent(
            seq: 1, paneID: "w1:p4", hibernatedSinceUnixMs: since))))
        XCTAssertEqual(tracker.phase(for: "w1:p4"), .sleeping(sinceUnixMs: since))

        tracker.beginWake(paneID: "w1:p4")
        XCTAssertEqual(tracker.phase(for: "w1:p4"), .waking(sinceUnixMs: since))

        XCTAssertTrue(tracker.apply(.paneWakeFailed(PaneWakeFailedEvent(
            seq: 2, paneID: "w1:p4", error: "timed out", attempts: 3))))
        XCTAssertEqual(tracker.phase(for: "w1:p4"),
                       .wakeFailed(sinceUnixMs: since, error: "timed out", attempts: 3))

        // Retry moves back to waking, preserving sinceUnixMs.
        tracker.beginWake(paneID: "w1:p4")
        XCTAssertEqual(tracker.phase(for: "w1:p4"), .waking(sinceUnixMs: since))

        // pane.woke clears the entry to awake.
        XCTAssertTrue(tracker.apply(.paneWoke(PaneWokeEvent(seq: 3, paneID: "w1:p4"))))
        XCTAssertEqual(tracker.phase(for: "w1:p4"), .awake)
        XCTAssertTrue(tracker.phases.isEmpty)
    }

    func testWakePaneClientCallAndSubscriptions() async throws {
        let transport = RecordingTransport(reply: RecordingTransport.okResult)
        let client = HerdrClient(transport: transport)

        try await client.wakePane(paneID: "w1:p4")
        let req = try transport.last()
        XCTAssertEqual(req.method, "pane.wake")
        XCTAssertEqual(req.params["pane_id"] as? String, "w1:p4")

        let without = HerdrClient.agentStatusSubscriptions(includeBackgroundWork: false, includeHibernation: false)
        XCTAssertFalse(without.contains { $0.type == .paneHibernated })

        let with = HerdrClient.agentStatusSubscriptions(includeBackgroundWork: false, includeHibernation: true)
        XCTAssertTrue(with.contains { $0.type == .paneHibernated })
        XCTAssertTrue(with.contains { $0.type == .paneWoke })
        XCTAssertTrue(with.contains { $0.type == .paneWakeFailed })
    }

    // MARK: - Formatting

    func testHibernationLabelFormatting() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let locale = Locale(identifier: "en_GB")

        // 2026-12-19 06:11:00 UTC vs 2026-12-19 08:00:00 UTC (same day)
        let sinceDate = utc.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 6, minute: 11))!
        let nowSameDay = utc.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 8, minute: 0))!
        let sinceMs = UInt64(sinceDate.timeIntervalSince1970 * 1000)

        let header = AgentHibernation.headerLabel(
            sinceUnixMs: sinceMs, now: nowSameDay, calendar: utc, locale: locale,
            timeZone: utc.timeZone)
        XCTAssertEqual(header, "Sleeping · since 06:11")

        let note = AgentHibernation.chatNote(
            sinceUnixMs: sinceMs, now: nowSameDay, calendar: utc, locale: locale,
            timeZone: utc.timeZone)
        XCTAssertEqual(note, "Sleeping since 06:11. Sending a message wakes it.")

        // Without timestamp
        XCTAssertEqual(AgentHibernation.headerLabel(sinceUnixMs: nil), "Sleeping")
        XCTAssertEqual(AgentHibernation.chatNote(sinceUnixMs: nil),
                       "Sleeping. Sending a message wakes it.")
    }

    func testChangedPaneIDsIsolatesPerPaneWakeTransitions() {
        var tracker = AgentWakeTracker()
        let initial = tracker

        // Hibernating pane B must report ONLY pane B, never unrelated pane A.
        let hibB: AgentStatusStreamLine = .paneHibernated(PaneHibernatedEvent(
            seq: 1, paneID: "w1:p010", hibernatedSinceUnixMs: 1_766_000_000_000
        ))
        XCTAssertTrue(tracker.apply(hibB))
        XCTAssertEqual(tracker.changedPaneIDs(from: initial), ["w1:p010"])
        XCTAssertFalse(tracker.changedPaneIDs(from: initial).contains("w1:p000"))

        // Waking pane B removes it from tracked phases and reports ONLY pane B.
        let afterHibB = tracker
        let wokeB: AgentStatusStreamLine = .paneWoke(PaneWokeEvent(seq: 2, paneID: "w1:p010"))
        XCTAssertTrue(tracker.apply(wokeB))
        XCTAssertEqual(tracker.changedPaneIDs(from: afterHibB), ["w1:p010"])

        // No-op transition reports empty set.
        let afterWokeB = tracker
        XCTAssertFalse(tracker.apply(wokeB))
        XCTAssertTrue(tracker.changedPaneIDs(from: afterWokeB).isEmpty)
    }

    func testFallbackPhaseMatchesTrackerFallback() throws {
        let sleeping = try decodeAgent("""
            {"pane_id":"w1:p4","name":"tpow-gpu","agent":"omp","agent_status":"idle","hibernated":true,"hibernated_since_unix_ms":1766121060000}
            """)
        let awake = try decodeAgent("""
            {"pane_id":"w1:p5","name":"jarvis","agent":"omp","agent_status":"idle"}
            """)
        let tracker = AgentWakeTracker()
        XCTAssertEqual(AgentWakeTracker.fallbackPhase(for: nil), .awake)
        XCTAssertEqual(AgentWakeTracker.fallbackPhase(for: awake), .awake)
        XCTAssertEqual(AgentWakeTracker.fallbackPhase(for: sleeping), .sleeping(sinceUnixMs: 1_766_121_060_000))
        XCTAssertEqual(tracker.phase(for: "w1:p4", fallback: sleeping), AgentWakeTracker.fallbackPhase(for: sleeping))
    }
}
