import Foundation
import XCTest
@testable import HerdrKit

final class SideTerminalScopeTests: XCTestCase {
    private struct TermSpec {
        let id: String
        let machine: String?
        let cwd: String?
        let fgCwd: String?

        init(_ id: String, machine: String? = "m1", cwd: String? = nil, fgCwd: String? = nil) {
            self.id = id
            self.machine = machine
            self.cwd = cwd
            self.fgCwd = fgCwd
        }
    }

    private func makeTerminal(_ spec: TermSpec) -> SessionTerminal {
        SessionTerminal(pane: PaneInfo(
            paneID: spec.id,
            workspaceID: "w1",
            cwd: spec.cwd,
            foregroundCwd: spec.fgCwd,
            label: spec.id
        ))
    }

    /// Mirrors all shared table cases plus the `cwd`/`foreground_cwd` cases.
    func testSharedTableCases() {
        struct Case {
            let name: String
            let machineID: String?
            let agentDirs: [String?]
            let homeDir: String?
            let terminals: [TermSpec]
            let selectedPaneID: String?
            let pinned: Set<String>
            let expectedVisible: [String]
            let expectedHidden: [String]
            let expectedActive: Bool
        }

        let cases: [Case] = [
            Case(
                name: "1. exact directory match",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b"), TermSpec("p2", cwd: "/x/y")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1"], expectedHidden: ["p2"], expectedActive: true
            ),
            Case(
                name: "2. subdirectory match",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b/sub/dir"), TermSpec("p2", cwd: "/a")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1"], expectedHidden: ["p2"], expectedActive: true
            ),
            Case(
                name: "3. sibling prefix rejected",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/bc"), TermSpec("p2", cwd: "/a/b")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p2"], expectedHidden: ["p1"], expectedActive: true
            ),
            Case(
                name: "4. trailing slashes normalized",
                machineID: "m1", agentDirs: ["/a/b///"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b/"), TermSpec("p2", cwd: "/a/b/c/")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1", "p2"], expectedHidden: [], expectedActive: true
            ),
            Case(
                name: "5. root directory never matches",
                machineID: "m1", agentDirs: ["/"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b"), TermSpec("p2", cwd: "/")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: ["p1", "p2"], expectedActive: true
            ),
            Case(
                name: "6. home directory /root never matches",
                machineID: "m1", agentDirs: ["/root"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/root/proj"), TermSpec("p2", cwd: "/root")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: ["p1", "p2"], expectedActive: true
            ),
            Case(
                name: "7. home directory /Users/alice never matches",
                machineID: "m1", agentDirs: ["/Users/alice"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/Users/alice/proj")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: ["p1"], expectedActive: true
            ),
            Case(
                name: "8. home directory /home/alice never matches",
                machineID: "m1", agentDirs: ["/home/alice"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/home/alice/proj")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: ["p1"], expectedActive: true
            ),
            Case(
                name: "9. explicit custom homeDir never matches",
                machineID: "m1", agentDirs: ["/srv/me"], homeDir: "/srv/me",
                terminals: [TermSpec("p1", cwd: "/srv/me/app")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: ["p1"], expectedActive: true
            ),
            Case(
                name: "10. unknown / empty agent directory",
                machineID: "m1", agentDirs: [""], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: ["p1"], expectedActive: true
            ),
            Case(
                name: "11. other machine rejected even with same cwd",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", machine: "m2", cwd: "/a/b"), TermSpec("p2", machine: "m1", cwd: "/a/b")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p2"], expectedHidden: ["p1"], expectedActive: true
            ),
            Case(
                name: "12. selected outsider stays in main part in order",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/x/y"), TermSpec("p2", cwd: "/a/b"), TermSpec("p3", cwd: "/z")],
                selectedPaneID: "p1", pinned: [],
                expectedVisible: ["p1", "p2"], expectedHidden: ["p3"], expectedActive: true
            ),
            Case(
                name: "13. hidden terminals keep original order for submenu",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/x/y"), TermSpec("p2", cwd: "/a/b"), TermSpec("p3", cwd: "/z")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p2"], expectedHidden: ["p1", "p3"], expectedActive: true
            ),
            Case(
                name: "14. HerdrUp folder sibling agent dir matches",
                machineID: "m1", agentDirs: ["/a/b", "/c/d"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b"), TermSpec("p2", cwd: "/c/d/sub"), TermSpec("p3", cwd: "/e/f")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1", "p2"], expectedHidden: ["p3"], expectedActive: true
            ),
            Case(
                name: "15. older server without cwd on any terminal",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: ""), TermSpec("p2", cwd: nil)],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1", "p2"], expectedHidden: [], expectedActive: false
            ),
            Case(
                name: "16. empty terminal list",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [],
                selectedPaneID: nil, pinned: [],
                expectedVisible: [], expectedHidden: [], expectedActive: false
            ),
            Case(
                name: "17. terminal without cwd mixed with modern terminals",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b"), TermSpec("p2", cwd: "")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1"], expectedHidden: ["p2"], expectedActive: true
            ),
            Case(
                name: "18. cwd matches and foreground_cwd does not -> visible",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/a/b", fgCwd: "/tmp")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1"], expectedHidden: [], expectedActive: true
            ),
            Case(
                name: "19. foreground_cwd matches and cwd does not -> visible",
                machineID: "m1", agentDirs: ["/a/b"], homeDir: nil,
                terminals: [TermSpec("p1", cwd: "/tmp", fgCwd: "/a/b/sub")],
                selectedPaneID: nil, pinned: [],
                expectedVisible: ["p1"], expectedHidden: [], expectedActive: true
            ),
        ]

        for c in cases {
            let owners = c.agentDirs.map { SideTerminalOwner(machineID: c.machineID, cwd: $0) }
            let machineByID = Dictionary(uniqueKeysWithValues: c.terminals.map { ($0.id, $0.machine) })
            let terms = c.terminals.map(makeTerminal)
            let result = SideTerminalScope.filter(
                terms,
                owners: owners,
                selectedPaneID: c.selectedPaneID,
                pinnedPaneIDs: c.pinned,
                homeDir: c.homeDir,
                terminalMachineID: { machineByID[$0.paneID] ?? nil }
            )
            XCTAssertEqual(result.visible.map(\.paneID), c.expectedVisible, "visible mismatch: \(c.name)")
            XCTAssertEqual(result.hidden.map(\.paneID), c.expectedHidden, "hidden mismatch: \(c.name)")
            XCTAssertEqual(result.scopingActive, c.expectedActive, "scopingActive mismatch: \(c.name)")
            XCTAssertEqual(result.hasHidden, c.expectedActive && !c.expectedHidden.isEmpty, "hasHidden mismatch: \(c.name)")
        }
    }

    func testPaneInfoDecodesCwdAndForegroundCwd() throws {
        let json = """
        {
          "pane_id": "w1:p9",
          "workspace_id": "w1",
          "cwd": "/root/a",
          "foreground_cwd": "/root/a/sub",
          "label": "Terminal 1"
        }
        """
        let pane = try JSONDecoder().decode(PaneInfo.self, from: Data(json.utf8))
        XCTAssertEqual(pane.cwd, "/root/a")
        XCTAssertEqual(pane.foregroundCwd, "/root/a/sub")
        let terminal = SessionTerminal(pane: pane)
        XCTAssertEqual(terminal.effectiveCwd, "/root/a/sub")
    }

    func testOwnersExcludeFederatedPeersAndFederatedSelf() throws {
        let localJSON = """
        {"pane_id":"w1:p1","name":"alpha","cwd":"/work/alpha"}
        """
        let peerJSON = """
        {"pane_id":"peer/w1:p3","name":"gamma","cwd":"/work/peer","machine_id":"peer-host"}
        """
        let localAgent = try JSONDecoder().decode(AgentInfo.self, from: Data(localJSON.utf8))
        let peerAgent = try JSONDecoder().decode(AgentInfo.self, from: Data(peerJSON.utf8))
        let folderDoc = AgentGroupsDocument(
            revision: 1,
            folders: [AgentFolder(id: "f1", name: "Team", order: 0, members: ["alpha", "beta", "gamma"])],
            stars: []
        )
        let peers = [
            SideTerminalOwnerByName(name: "alpha", paneID: "w1:p1", owner: SideTerminalOwner(machineID: nil, cwd: "/work/alpha")),
            SideTerminalOwnerByName(name: "beta", paneID: "w1:p2", owner: SideTerminalOwner(machineID: nil, cwd: "/work/beta")),
            SideTerminalOwnerByName(name: "gamma", paneID: "peer/w1:p3", owner: SideTerminalOwner(machineID: "peer-host", cwd: "/work/peer")),
        ]

        let localOwners = SideTerminalScope.owners(for: localAgent, folderDocument: folderDoc, peers: peers)
        XCTAssertEqual(localOwners.map(\.cwd), ["/work/alpha", "/work/beta"])

        let peerOwners = SideTerminalScope.owners(for: peerAgent, folderDocument: folderDoc, peers: peers)
        XCTAssertEqual(peerOwners.map(\.cwd), ["/work/peer"])
    }

    func testMissingDirectoryErrorDetection() {
        XCTAssertTrue(SideTerminalScope.isMissingDirectoryError(APIError(code: "pane_split_failed", message: "No such file or directory (os error 2)")))
        XCTAssertTrue(SideTerminalScope.isMissingDirectoryError(APIError(code: "pane_split_failed", message: "cwd does not exist: /deleted/worktree")))
        XCTAssertTrue(SideTerminalScope.isMissingDirectoryError(APIError(code: "pane_split_failed", message: "Not a directory (os error 20)")))
        XCTAssertTrue(SideTerminalScope.isMissingDirectoryMessage("spawn failed: ENOENT"))
        XCTAssertFalse(SideTerminalScope.isMissingDirectoryError(APIError(code: "permission_denied", message: "Permission denied")))
        XCTAssertFalse(SideTerminalScope.isMissingDirectoryError(APIError(code: "pane_not_found", message: "pane not found")))
    }
}
