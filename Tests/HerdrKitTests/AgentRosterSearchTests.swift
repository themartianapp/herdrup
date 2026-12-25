import Foundation
import XCTest
@testable import HerdrKit

final class AgentRosterSearchTests: XCTestCase {
    private func agent(
        paneID: String,
        name: String? = nil,
        status: String = "idle",
        title: String? = nil,
        machineID: String? = nil,
        machineLabel: String? = nil,
        archived: Bool = false
    ) throws -> AgentInfo {
        var object: [String: Any] = ["pane_id": paneID, "agent_status": status]
        if let name { object["name"] = name }
        if let title { object["terminal_title_stripped"] = title }
        if let machineID { object["machine_id"] = machineID }
        if let machineLabel { object["machine_label"] = machineLabel }
        if archived { object["archived"] = ["archived_unix_ms": 1_700_000_000_000] }
        return try JSONDecoder().decode(AgentInfo.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testMatchesDisplayNameRawPeerAliasAndTerminalTitleCaseInsensitively() throws {
        let infos = try [
            agent(paneID: "w1:p0", name: "jarvis", status: "blocked", title: "triaging search hang"),
            agent(paneID: "peer1/w1:p1", name: "peer1/relay-bot", status: "working",
                  title: "cargo nextest", machineID: "peer1", machineLabel: "Build Box"),
            agent(paneID: "w1:p2", name: "quiet-agent", status: "idle", title: "standing by"),
            agent(paneID: "w1:p3", name: "archived-jarvis", status: "idle", title: "old", archived: true),
        ]
        let list = AgentList(agents: infos)

        // Matches display name case-insensitively and excludes archived rows (already out of list.rows).
        let byName = AgentRosterSearch.filter(rows: list.rows, stars: ["jarvis"], query: "JARV")
        XCTAssertEqual(byName.map(\.id), ["w1:p0"])
        XCTAssertEqual(byName.first?.starred, true)

        // Matches raw peer alias even when machineLabel replaced the prefix in displayName.
        let byRawAlias = AgentRosterSearch.filter(rows: list.rows, query: "peer1")
        XCTAssertEqual(byRawAlias.map(\.id), ["peer1/w1:p1"])

        // Matches machine label in displayName.
        let byLabel = AgentRosterSearch.filter(rows: list.rows, query: "build box")
        XCTAssertEqual(byLabel.map(\.id), ["peer1/w1:p1"])

        // Matches stripped terminal title.
        let byTitle = AgentRosterSearch.filter(rows: list.rows, query: "NEXTEST")
        XCTAssertEqual(byTitle.map(\.id), ["peer1/w1:p1"])

        // Preserves AgentList priority order (needsYou -> working -> idle).
        let all = AgentRosterSearch.filter(rows: list.rows, query: "a")
        XCTAssertEqual(all.map(\.id), ["w1:p0", "peer1/w1:p1", "w1:p2"])
    }

    /// The unfiltered list's rule holds in search too: starred first within a state, never
    /// ahead of a more urgent one (#1396).
    func testStarredMatchesComeFirstWithinTheirStateOnly() throws {
        let list = AgentList(agents: try [
            agent(paneID: "w1:p0", name: "jarvis", status: "blocked"),
            agent(paneID: "w1:p1", name: "vetrina", status: "blocked"),
            agent(paneID: "w1:p2", name: "atlas", status: "working"),
            agent(paneID: "w1:p3", name: "enyo-a", status: "idle"),
            agent(paneID: "w1:p4", name: "gaia", status: "idle"),
        ])
        let plain = AgentRosterSearch.filter(rows: list.rows, query: "a").map(\.id)
        let last = try XCTUnwrap(plain.last)
        let lastName = try XCTUnwrap(list.rows.first { $0.id == last }?.info.name)
        let secondName = try XCTUnwrap(list.rows.first { $0.id == plain[1] }?.info.name)
        let starred = AgentRosterSearch.filter(rows: list.rows, stars: [lastName, secondName], query: "a")
        XCTAssertEqual(starred.map(\.id), [plain[1], plain[0], plain[2], plain[4], plain[3]])
        XCTAssertEqual(starred.map(\.starred), [true, false, false, true, false])
    }

    func testMemoFiltersOncePerQueryOrSourceChangeAndSkipsRedundantEvaluations() throws {
        let infos = try (0..<150).map { i in
            try agent(
                paneID: String(format: "w1:p%03d", i),
                name: i < 5 ? "infra-\(i)" : String(format: "idle-worker-%03d", i),
                status: i < 5 ? "blocked" : "idle",
                title: "task \(i)"
            )
        }
        let list = AgentList(agents: infos)
        let stars: Set<String> = ["infra-0"]
        var memo = AgentRosterSearchMemo()

        // Empty query never filters.
        XCTAssertFalse(memo.update(rows: list.rows, stars: stars, query: ""))
        XCTAssertEqual(memo.filterCount, 0)
        XCTAssertTrue(memo.results.isEmpty)

        // First non-empty query filters once.
        XCTAssertTrue(memo.update(rows: list.rows, stars: stars, query: "i"))
        XCTAssertEqual(memo.filterCount, 1)
        XCTAssertEqual(memo.results.count, 150)
        XCTAssertEqual(memo.results.first?.id, "w1:p000")
        XCTAssertEqual(memo.results.first?.starred, true)

        // Repeated reads with unchanged inputs are cache hits (no re-filter).
        XCTAssertFalse(memo.update(rows: list.rows, stars: stars, query: "i"))
        XCTAssertFalse(memo.update(rows: list.rows, stars: stars, query: "i"))
        XCTAssertEqual(memo.filterCount, 1)

        // Refining query re-filters once.
        XCTAssertTrue(memo.update(rows: list.rows, stars: stars, query: "inf"))
        XCTAssertEqual(memo.filterCount, 2)
        XCTAssertEqual(memo.results.count, 5)

        // Star set change while searching re-filters once.
        XCTAssertTrue(memo.update(rows: list.rows, stars: ["infra-0", "infra-1"], query: "inf"))
        XCTAssertEqual(memo.filterCount, 3)
        XCTAssertEqual(memo.results.filter(\.starred).map(\.id), ["w1:p000", "w1:p001"])

        // Clearing resets results without incrementing filterCount.
        XCTAssertFalse(memo.update(rows: list.rows, stars: ["infra-0", "infra-1"], query: ""))
        XCTAssertEqual(memo.filterCount, 3)
        XCTAssertTrue(memo.results.isEmpty)
    }

    func testStarredFirstHelperMatchesBetweenFolderLayoutAndSearch() throws {
        let rows = AgentList(agents: try [
            agent(paneID: "w1:p0", name: "alpha", status: "idle"),
            agent(paneID: "w1:p1", name: "beta", status: "idle"),
            agent(paneID: "w1:p2", name: "gamma", status: "idle"),
            agent(paneID: "w1:p3", name: nil, status: "idle", title: "delta-a"),
        ]).rows
        let stars: Set<String> = ["gamma"]
        let ordered = AgentFolderLayout.starredFirst(rows, stars: stars)
        let searched = AgentRosterSearch.filter(rows: rows, stars: stars, query: "a")
        XCTAssertEqual(searched.map(\.id), ordered.map(\.id))
        XCTAssertEqual(searched.map(\.starred), ordered.map { AgentFolderLayout.isStarred($0, stars: stars) })
    }
}
