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
