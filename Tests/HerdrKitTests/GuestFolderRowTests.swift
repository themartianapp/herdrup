import Foundation
import XCTest
@testable import HerdrKit

/// A guest's folder share drawn as the owner's folder row: the summary the row reads is
/// built from the host's live members.
final class GuestFolderRowTests: XCTestCase {
    private func agents(_ json: String) throws -> [AgentInfo] {
        try JSONDecoder().decode([AgentInfo].self, from: Data(json.utf8))
    }

    /// How a guest host lists a folder: a running blocked member, a running idle one, and one
    /// whose agent has exited (the paused projection: `unknown`, `guest_running: false`).
    private var listing: String {
        #"""
        [{"terminal_id":"t-docs","pane_id":"w1:p1","name":"enyo-docs","agent":"omp","agent_status":"idle","guest_running":true},
         {"terminal_id":"t-db","pane_id":"w1:p2","name":"enyo-db","agent":"omp","agent_status":"unknown","guest_running":false},
         {"terminal_id":"t-agy","pane_id":"w1:p3","name":"enyo-agy","agent":"agy","agent_status":"blocked","guest_running":true}]
        """#
    }

    func testAMemberTheHostReportsNotRunningIsStoppedInTheFolderRow() throws {
        let rows = AgentFolderSummary.guestFolderRows(try agents(listing))
        let summary = AgentFolderSummary.guestFolderShare(id: "cdf202b89b7a", name: "lenscale",
                                                          members: rows, isOpen: false)

        XCTAssertEqual(summary.stoppedCount, 1, "the exited enyo-db counts in the stopped pill")
        XCTAssertEqual(summary.waitingCount, 1, "the blocked enyo-agy counts in the waiting pill")
        XCTAssertEqual(summary.summaryLine, "enyo-agy needs you · enyo-db stopped")
        XCTAssertEqual(rows.map(\.info.name), ["enyo-agy", "enyo-db", "enyo-docs"],
                       "members read most urgent first, the exited one before the idle one")
    }

    func testTheFolderRowNamesTheShareAndCountsEveryLiveMember() throws {
        let rows = AgentFolderSummary.guestFolderRows(try agents(listing))
        let summary = AgentFolderSummary.guestFolderShare(id: "cdf202b89b7a", name: "lenscale",
                                                          members: rows, isOpen: true)

        XCTAssertEqual(summary.folder.id, "cdf202b89b7a")
        XCTAssertEqual(summary.folder.name, "lenscale")
        XCTAssertEqual(summary.agentCountText, "3 agents")
        XCTAssertTrue(summary.isOpen)
        XCTAssertEqual(summary.accessibilityLabel(includeBackgroundWork: false),
                       "lenscale, 3 agents, enyo-agy needs you · enyo-db stopped")
    }

    func testAnEmptyFolderShareReadsEmpty() {
        let summary = AgentFolderSummary.guestFolderShare(
            id: "research", name: "Research", members: AgentFolderSummary.guestFolderRows([]), isOpen: false)

        XCTAssertEqual(summary.agentCountText, "0 agents")
        XCTAssertEqual(summary.summaryLine, "empty")
        XCTAssertEqual(summary.waitingCount + summary.stoppedCount, 0)
    }
}
