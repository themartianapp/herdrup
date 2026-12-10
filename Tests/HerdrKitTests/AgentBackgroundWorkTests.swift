import Foundation
import XCTest
@testable import HerdrKit

/// Wire decoding, capability gating, live-event patching, and section counting for
/// `AgentInfo.background_work` (option D).
final class AgentBackgroundWorkTests: XCTestCase {
    private func decodeAgent(_ json: String) throws -> AgentInfo {
        try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
    }

    func testDecodesBackgroundWorkPresentAndSumsTotal() throws {
        let info = try decodeAgent(
            #"{"pane_id":"w3:p2","name":"aste-screener","agent":"omp","agent_status":"idle","background_work":{"subagents":2,"reviews":1,"ci_checks":0}}"#)
        XCTAssertEqual(info.backgroundWork, AgentBackgroundWork(subagents: 2, reviews: 1, ciChecks: 0))
        XCTAssertEqual(info.backgroundWorkTotal, 3)

        let ciOnly = try decodeAgent(
            #"{"pane_id":"w4:p1","name":"discovery","agent":"agy","agent_status":"idle","background_work":{"subagents":0,"reviews":0,"ci_checks":1}}"#)
        XCTAssertEqual(ciOnly.backgroundWork, AgentBackgroundWork(subagents: 0, reviews: 0, ciChecks: 1))
        XCTAssertEqual(ciOnly.backgroundWorkTotal, 1)
    }

    func testDecodesBackgroundWorkAbsentAsNilAndTotalZero() throws {
        let info = try decodeAgent(
            #"{"pane_id":"w4:p2","name":"bank-qa","agent":"claude","agent_status":"idle"}"#)
        XCTAssertNil(info.backgroundWork)
        XCTAssertEqual(info.backgroundWorkTotal, 0)
    }

    func testDecodesBackgroundWorkAllZerosAsPresentWithTotalZero() throws {
        let info = try decodeAgent(
            #"{"pane_id":"w3:p1","name":"clientloop","agent":"omp","agent_status":"idle","background_work":{"subagents":0,"reviews":0,"ci_checks":0}}"#)
        XCTAssertEqual(info.backgroundWork, AgentBackgroundWork(subagents: 0, reviews: 0, ciChecks: 0))
        XCTAssertEqual(info.backgroundWorkTotal, 0)
    }

    func testServerCapabilitiesDecodesAgentBackgroundWork() throws {
        let supported = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"events_v2":true,"agent_background_work":true}"#.utf8))
        XCTAssertTrue(supported.agentBackgroundWork)

        let legacy = try JSONDecoder().decode(
            ServerCapabilities.self,
            from: Data(#"{"events_v2":true}"#.utf8))
        XCTAssertFalse(legacy.agentBackgroundWork)
    }

    func testStatusStreamDecodesAndPatchesBackgroundWorkChanged() throws {
        let updateLine = try AgentStatusStreamLine.decode(
            #"{"seq":51,"event":"agent.background_work_changed","data":{"pane_id":"w3:p2","background_work":{"subagents":1,"reviews":2,"ci_checks":1}}}"#)
        let expected = AgentBackgroundWorkChange(
            seq: 51,
            paneID: "w3:p2",
            backgroundWork: AgentBackgroundWork(subagents: 1, reviews: 2, ciChecks: 1))
        XCTAssertEqual(updateLine, .backgroundWorkChanged(expected))
        XCTAssertFalse(updateLine.requiresRosterReload)
        XCTAssertEqual(updateLine.liveUpdate, .backgroundWork(expected))

        let row = try decodeAgent(
            #"{"pane_id":"w3:p2","name":"aste-screener","agent":"omp","agent_status":"idle"}"#)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        guard case .patch(let patched) = [row].effect(of: updateLine, receivedAt: now) else {
            return XCTFail("expected in-place patch")
        }
        XCTAssertEqual(patched.first?.backgroundWorkTotal, 4)

        let clearLine = try AgentStatusStreamLine.decode(
            #"{"seq":52,"event":"agent.background_work_changed","data":{"pane_id":"w3:p2","background_work":null}}"#)
        guard case .patch(let cleared) = patched.effect(of: clearLine, receivedAt: now) else {
            return XCTFail("expected in-place clear patch")
        }
        XCTAssertNil(cleared.first?.backgroundWork)
        XCTAssertEqual(cleared.first?.backgroundWorkTotal, 0)
    }

    func testStatusSubscriptionsGateBackgroundWorkEventOnCapability() {
        let withoutCap = HerdrClient.agentStatusSubscriptions(includeBackgroundWork: false)
        XCTAssertFalse(withoutCap.contains { $0.type == .agentBackgroundWorkChanged })

        let withCap = HerdrClient.agentStatusSubscriptions(includeBackgroundWork: true)
        XCTAssertTrue(withCap.contains { $0.type == .agentBackgroundWorkChanged })
    }

    func testFolderLayoutSectionCountsIdleAgentsWithBackgroundWorkWithoutDoubleCounting() throws {
        let looseBusy = try decodeAgent(
            #"{"pane_id":"w3:p2","name":"aste-screener","agent":"omp","agent_status":"idle","background_work":{"subagents":2,"reviews":1,"ci_checks":0}}"#)
        let loosePlain = try decodeAgent(
            #"{"pane_id":"w4:p2","name":"bank-qa","agent":"claude","agent_status":"idle"}"#)
        let folderBusy = try decodeAgent(
            #"{"pane_id":"w4:p1","name":"discovery","agent":"agy","agent_status":"idle","background_work":{"subagents":0,"reviews":0,"ci_checks":1}}"#)
        let folderZero = try decodeAgent(
            #"{"pane_id":"w3:p1","name":"clientloop","agent":"omp","agent_status":"idle","background_work":{"subagents":0,"reviews":0,"ci_checks":0}}"#)
        let agents = [looseBusy, loosePlain, folderBusy, folderZero]
        let list = AgentList(agents: agents, livePaneIDs: Set(agents.map(\.paneID)))
        let folder = AgentFolder(id: "f-idle", name: "IdleFolder", order: 0,
                                 members: ["discovery", "clientloop"])
        let doc = AgentGroupsDocument(folders: [folder])

        let closed = AgentFolderLayout(sections: list.sections, groups: doc, openFolders: [])
        XCTAssertEqual(closed.sections.first?.agentCount, 4)
        XCTAssertEqual(closed.sections.first?.backgroundWorkAgentCount, 2)

        let open = AgentFolderLayout(sections: list.sections, groups: doc, openFolders: ["f-idle"])
        XCTAssertEqual(open.sections.first?.agentCount, 4)
        XCTAssertEqual(open.sections.first?.backgroundWorkAgentCount, 2,
                       "open folder members must not be double-counted")
    }

    func testFolderSummarySumsBackgroundWorkAcrossMembersInCollapsedAndExpandedStates() throws {
        let memberA = try decodeAgent(
            #"{"pane_id":"w1:p1","name":"enyo-review","agent":"omp","agent_status":"blocked","background_work":{"subagents":2,"reviews":1,"ci_checks":0}}"#)
        let memberB = try decodeAgent(
            #"{"pane_id":"w3:p1","name":"enyo-scout","agent":"agy","agent_status":"idle","background_work":{"subagents":1,"reviews":0,"ci_checks":2}}"#)
        let memberC = try decodeAgent(
            #"{"pane_id":"w2:p1","name":"enyo-working","agent":"omp","agent_status":"working","background_work":{"subagents":4,"reviews":2,"ci_checks":1}}"#)
        let agents = [memberA, memberB, memberC]
        let list = AgentList(agents: agents, livePaneIDs: Set(agents.map(\.paneID)))
        let folder = AgentFolder(id: "f-enyo", name: "Enyo", order: 0,
                                 members: ["enyo-review", "enyo-scout", "enyo-working"])
        let doc = AgentGroupsDocument(folders: [folder])

        for openFolders in [Set<String>(), Set(["f-enyo"])] {
            let layout = AgentFolderLayout(sections: list.sections, groups: doc, openFolders: openFolders)
            guard case .folder(let summary) = try XCTUnwrap(layout.sections.first?.items.first) else {
                return XCTFail("expected folder summary item")
            }
            XCTAssertEqual(summary.isOpen, openFolders.contains("f-enyo"))
            // Sums non-working members (blocked + idle = 6) and excludes the working member (7),
            // matching individual row BackgroundWorkMark visibility and Desktop #1093.
            XCTAssertEqual(summary.backgroundWork, AgentBackgroundWork(subagents: 3, reviews: 1, ciChecks: 2))
            XCTAssertEqual(summary.backgroundWorkTotal, 6)
            XCTAssertEqual(summary.backgroundWork?.accessibilityLabel,
                           "6 running in background: 3 subagents, 1 review, 2 CI checks")
            XCTAssertEqual(summary.accessibilityLabel(includeBackgroundWork: true),
                           "Enyo, 3 agents, enyo-review needs you, 6 running in background: 3 subagents, 1 review, 2 CI checks")
            XCTAssertEqual(summary.accessibilityLabel(includeBackgroundWork: false),
                           "Enyo, 3 agents, enyo-review needs you")
        }
    }

    func testFolderSummaryBackgroundWorkIsNilWhenEmptyOrAllMembersIdleZeroOrNil() throws {
        let nilMember = try decodeAgent(
            #"{"pane_id":"w4:p2","name":"bank-qa","agent":"claude","agent_status":"idle"}"#)
        let zeroMember = try decodeAgent(
            #"{"pane_id":"w3:p1","name":"clientloop","agent":"omp","agent_status":"idle","background_work":{"subagents":0,"reviews":0,"ci_checks":0}}"#)
        let agents = [nilMember, zeroMember]
        let list = AgentList(agents: agents, livePaneIDs: Set(agents.map(\.paneID)))
        let quietFolder = AgentFolder(id: "f-quiet", name: "Quiet", order: 0,
                                      members: ["bank-qa", "clientloop"])
        let emptyFolder = AgentFolder(id: "f-empty", name: "Empty", order: 1,
                                      members: ["retired"])
        let doc = AgentGroupsDocument(folders: [quietFolder, emptyFolder])
        let layout = AgentFolderLayout(sections: list.sections, groups: doc, openFolders: [])

        guard case .folder(let quietSummary) = try XCTUnwrap(layout.sections.first?.items.first) else {
            return XCTFail("expected Quiet folder summary")
        }
        XCTAssertNil(quietSummary.backgroundWork)
        XCTAssertEqual(quietSummary.backgroundWorkTotal, 0)
        XCTAssertEqual(quietSummary.accessibilityLabel(includeBackgroundWork: true),
                       "Quiet, 2 agents, idle")

        let emptySummary = try XCTUnwrap(layout.emptyFolders.first)
        XCTAssertNil(emptySummary.backgroundWork)
        XCTAssertEqual(emptySummary.backgroundWorkTotal, 0)
        XCTAssertEqual(emptySummary.accessibilityLabel(includeBackgroundWork: true),
                       "Empty, 0 agents, empty")
        XCTAssertNil(AgentBackgroundWork.sum([AgentBackgroundWork?]()))
        XCTAssertNil(AgentBackgroundWork(subagents: 0, reviews: 0, ciChecks: 0).accessibilityLabel)
    }

    func testFolderSummaryExcludesOtherFoldersLooseAndArchivedAgents() throws {
        let inFolderActive = try decodeAgent(
            #"{"pane_id":"w3:p1","name":"alpha-1","agent":"omp","agent_status":"idle","background_work":{"subagents":1,"reviews":0,"ci_checks":1}}"#)
        let inFolderNil = try decodeAgent(
            #"{"pane_id":"w3:p2","name":"alpha-2","agent":"claude","agent_status":"idle"}"#)
        let archivedInFolder = try decodeAgent(
            #"{"pane_id":"","terminal_id":"t-arch","name":"alpha-arch","agent":"omp","agent_status":"idle","archived":{"archived_unix_ms":1790000000000},"background_work":{"subagents":9,"reviews":9,"ci_checks":9}}"#)
        let otherFolderAgent = try decodeAgent(
            #"{"pane_id":"w3:p3","name":"beta-1","agent":"omp","agent_status":"idle","background_work":{"subagents":4,"reviews":2,"ci_checks":0}}"#)
        let looseAgent = try decodeAgent(
            #"{"pane_id":"w3:p4","name":"loose-1","agent":"agy","agent_status":"idle","background_work":{"subagents":5,"reviews":5,"ci_checks":5}}"#)
        let agents = [inFolderActive, inFolderNil, archivedInFolder, otherFolderAgent, looseAgent]
        let list = AgentList(agents: agents, livePaneIDs: Set(agents.filter { !$0.paneID.isEmpty }.map(\.paneID)))
        let alpha = AgentFolder(id: "f-alpha", name: "Alpha", order: 0,
                                members: ["alpha-1", "alpha-2", "alpha-arch"])
        let beta = AgentFolder(id: "f-beta", name: "Beta", order: 1,
                               members: ["beta-1"])
        let doc = AgentGroupsDocument(folders: [alpha, beta])
        let layout = AgentFolderLayout(sections: list.sections, groups: doc, openFolders: [])

        let folderSummaries: [String: AgentFolderSummary] = Dictionary(uniqueKeysWithValues:
            layout.sections.flatMap(\.items).compactMap { item in
                guard case .folder(let summary) = item else { return nil }
                return (summary.folder.id, summary)
            })

        let alphaSummary = try XCTUnwrap(folderSummaries["f-alpha"])
        XCTAssertEqual(alphaSummary.backgroundWork, AgentBackgroundWork(subagents: 1, reviews: 0, ciChecks: 1))
        XCTAssertEqual(alphaSummary.backgroundWorkTotal, 2)
        XCTAssertEqual(alphaSummary.backgroundWork?.accessibilityLabel,
                       "2 running in background: 1 subagent, 1 CI check")

        let betaSummary = try XCTUnwrap(folderSummaries["f-beta"])
        XCTAssertEqual(betaSummary.backgroundWork, AgentBackgroundWork(subagents: 4, reviews: 2, ciChecks: 0))
        XCTAssertEqual(betaSummary.backgroundWorkTotal, 6)

        // Direct construction guard: archived rows passed directly are still excluded.
        let directWithArchived = AgentFolderSummary(
            folder: alpha,
            members: [AgentRow(info: inFolderActive), AgentRow(info: archivedInFolder, isLive: false)],
            isOpen: false)
        XCTAssertEqual(directWithArchived.backgroundWorkTotal, 2)
    }

    func testBackgroundWorkSumUsesSaturatingAdditionAndClampsNegatives() {
        let saturated = AgentBackgroundWork.sum([
            AgentBackgroundWork(subagents: Int.max, reviews: 1, ciChecks: 0),
            AgentBackgroundWork(subagents: 5, reviews: Int.max, ciChecks: 2),
        ])
        XCTAssertEqual(saturated?.subagents, Int.max)
        XCTAssertEqual(saturated?.reviews, Int.max)
        XCTAssertEqual(saturated?.ciChecks, 2)
        XCTAssertEqual(saturated?.total, Int.max)

        let clamped = AgentBackgroundWork.sum([
            AgentBackgroundWork(subagents: -4, reviews: 2, ciChecks: -1),
            AgentBackgroundWork(subagents: 1, reviews: -5, ciChecks: 0),
        ])
        XCTAssertEqual(clamped, AgentBackgroundWork(subagents: 1, reviews: 2, ciChecks: 0))
        XCTAssertEqual(clamped?.total, 3)
    }

    func testFolderSummaryTracksSingleAndMultiAgentLiveTransitionsWithoutBreakingIdentity() throws {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        var agents = try [
            decodeAgent(#"{"pane_id":"w3:p1","name":"a1","agent":"omp","agent_status":"idle"}"#),
            decodeAgent(#"{"pane_id":"w3:p2","name":"a2","agent":"agy","agent_status":"idle"}"#),
        ]
        let singleDoc = AgentGroupsDocument(folders: [
            AgentFolder(id: "f-one", name: "Solo", order: 0, members: ["a1"]),
        ])
        let multiDoc = AgentGroupsDocument(folders: [
            AgentFolder(id: "f-team", name: "Team", order: 0, members: ["a1", "a2"]),
        ])

        func folderItem(in doc: AgentGroupsDocument, open: Set<String>) throws -> (id: String, summary: AgentFolderSummary) {
            let list = AgentList(agents: agents, livePaneIDs: Set(agents.map(\.paneID)))
            let layout = AgentFolderLayout(sections: list.sections, groups: doc, openFolders: open)
            let item = try XCTUnwrap(layout.sections.first?.items.first)
            guard case .folder(let summary) = item else {
                XCTFail("expected folder item")
                throw NSError(domain: "test", code: 1)
            }
            return (item.id, summary)
        }

        func patch(_ json: String) throws {
            let line = try AgentStatusStreamLine.decode(json)
            guard case .patch(let next) = agents.effect(of: line, receivedAt: now) else {
                return XCTFail("expected patch for \(json)")
            }
            agents = next
        }

        // Initial: 0 across both single-agent and multi-agent folders.
        let initialSingle = try folderItem(in: singleDoc, open: ["f-one"])
        let initialMulti = try folderItem(in: multiDoc, open: ["f-team"])
        XCTAssertNil(initialSingle.summary.backgroundWork)
        XCTAssertEqual(initialSingle.summary.backgroundWorkTotal, 0)
        XCTAssertNil(initialMulti.summary.backgroundWork)
        XCTAssertEqual(initialMulti.summary.backgroundWorkTotal, 0)

        // 0 -> 5 (a1 gets 2 subagents + 1 review = 3; a2 gets 2 CI checks = 2 -> team total 5).
        try patch(#"{"seq":1,"event":"agent.background_work_changed","data":{"pane_id":"w3:p1","background_work":{"subagents":2,"reviews":1,"ci_checks":0}}}"#)
        try patch(#"{"seq":2,"event":"agent.background_work_changed","data":{"pane_id":"w3:p2","background_work":{"subagents":0,"reviews":0,"ci_checks":2}}}"#)
        let atFiveSingle = try folderItem(in: singleDoc, open: ["f-one"])
        let atFiveMulti = try folderItem(in: multiDoc, open: ["f-team"])
        XCTAssertEqual(atFiveSingle.id, initialSingle.id)
        XCTAssertNotEqual(atFiveSingle.summary, initialSingle.summary, "Equatable must see member backgroundWork change")
        XCTAssertEqual(atFiveSingle.summary.backgroundWorkTotal, 3)
        XCTAssertEqual(atFiveMulti.id, initialMulti.id)
        XCTAssertTrue(atFiveMulti.summary.isOpen)
        XCTAssertNotEqual(atFiveMulti.summary, initialMulti.summary)
        XCTAssertEqual(atFiveMulti.summary.backgroundWork, AgentBackgroundWork(subagents: 2, reviews: 1, ciChecks: 2))
        XCTAssertEqual(atFiveMulti.summary.backgroundWorkTotal, 5)

        // 5 -> 2 (a1 clears to 0, a2 stays at 2).
        try patch(#"{"seq":3,"event":"agent.background_work_changed","data":{"pane_id":"w3:p1","background_work":{"subagents":0,"reviews":0,"ci_checks":0}}}"#)
        let atTwoSingle = try folderItem(in: singleDoc, open: ["f-one"])
        let atTwoMulti = try folderItem(in: multiDoc, open: ["f-team"])
        XCTAssertNil(atTwoSingle.summary.backgroundWork)
        XCTAssertEqual(atTwoSingle.summary.backgroundWorkTotal, 0)
        XCTAssertEqual(atTwoMulti.id, initialMulti.id)
        XCTAssertTrue(atTwoMulti.summary.isOpen)
        XCTAssertNotEqual(atTwoMulti.summary, atFiveMulti.summary)
        XCTAssertEqual(atTwoMulti.summary.backgroundWork, AgentBackgroundWork(subagents: 0, reviews: 0, ciChecks: 2))
        XCTAssertEqual(atTwoMulti.summary.backgroundWorkTotal, 2)

        // 2 -> 0 (a2 clears to nil).
        try patch(#"{"seq":4,"event":"agent.background_work_changed","data":{"pane_id":"w3:p2","background_work":null}}"#)
        let atZeroMulti = try folderItem(in: multiDoc, open: ["f-team"])
        XCTAssertEqual(atZeroMulti.id, initialMulti.id)
        XCTAssertTrue(atZeroMulti.summary.isOpen)
        XCTAssertNotEqual(atZeroMulti.summary, atTwoMulti.summary)
        XCTAssertNil(atZeroMulti.summary.backgroundWork)
        XCTAssertEqual(atZeroMulti.summary.backgroundWorkTotal, 0)
    }

    #if DEBUG
    func testMockBackgroundWorkFixtureDecodesCleanly() async throws {
        struct Transport: HerdrTransport {
            func roundTrip(_ requestLine: String) async throws -> String {
                MockWireFixtures.agentListWithBackgroundWork
            }
            func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
                AsyncThrowingStream { $0.finish() }
            }
        }
        let listing = try await HerdrClient(transport: Transport()).agentListing()
        XCTAssertEqual(listing.originCapabilities?.agentBackgroundWork, true)
        let byPane = Dictionary(uniqueKeysWithValues: listing.agents.map { ($0.paneID, $0) })
        XCTAssertEqual(byPane["w3:p2"]?.backgroundWorkTotal, 3)
        XCTAssertEqual(byPane["w4:p1"]?.backgroundWorkTotal, 1)
        XCTAssertEqual(byPane["w3:p1"]?.backgroundWorkTotal, 0)
        XCTAssertNil(byPane["w4:p2"]?.backgroundWork)
        XCTAssertEqual(byPane["w2:p2"]?.backgroundWorkTotal, 2)
    }
    #endif
}
