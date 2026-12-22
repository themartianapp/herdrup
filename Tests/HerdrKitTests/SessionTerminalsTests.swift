import Foundation
import XCTest
@testable import HerdrKit

final class SessionTerminalsTests: XCTestCase {

    // MARK: - List filtering & server order

    func testListReturnsOnlyNonAgentPanesInServerOrder() {
        let panes = [
            PaneInfo(paneID: "w1:p1", terminalID: "t1", workspaceID: "w1", tabID: "tab1", label: "jarvis", agent: "claude", hasAgentSession: true),
            PaneInfo(paneID: "w2:p3", terminalID: "t2", workspaceID: "w2", tabID: "tab1", label: "build logs"),
            PaneInfo(paneID: "w1:p2", terminalID: "t3", workspaceID: "w1", tabID: "tab1", label: nil, agent: "codex"),
            PaneInfo(paneID: "w1:p3", terminalID: "t4", workspaceID: "w1", tabID: "tab1", label: "orphan-session", agent: nil, hasAgentSession: true),
            PaneInfo(paneID: "w1:p4", terminalID: "t5", workspaceID: "w1", tabID: "tab1", label: nil, agent: "   ", hasAgentSession: false),
            PaneInfo(paneID: "w3:p1", terminalID: "t6", workspaceID: "w3", tabID: "tab2", label: "Terminal 1", agent: "", hasAgentSession: false),
        ]

        let terminals = SessionTerminals.list(from: panes)
        XCTAssertEqual(terminals.map(\.paneID), ["w2:p3", "w1:p4", "w3:p1"])
        XCTAssertEqual(terminals.map(\.label), ["build logs", "Terminal", "Terminal 1"])
        XCTAssertEqual(terminals.map(\.hasServerLabel), [true, false, true])
    }

    func testLabelFallsBackToTerminalWhenNilOrBlank() {
        let panes = [
            PaneInfo(paneID: "w1:p1", label: nil),
            PaneInfo(paneID: "w1:p2", label: ""),
            PaneInfo(paneID: "w1:p3", label: "   \n\t  "),
            PaneInfo(paneID: "w1:p4", label: "  deploy  "),
        ]
        let terminals = SessionTerminals.list(from: panes)
        XCTAssertEqual(terminals.map(\.label), ["Terminal", "Terminal", "Terminal", "deploy"])
        XCTAssertEqual(terminals.map(\.hasServerLabel), [false, false, false, true])
    }

    // MARK: - Next free "Terminal N"

    func testNextDefaultLabelUsesLowestFreeFromServerLabels() {
        XCTAssertEqual(SessionTerminals.nextDefaultLabel(existingLabels: []), "Terminal 1")
        XCTAssertEqual(SessionTerminals.nextDefaultLabel(existingLabels: [nil, "build logs"]), "Terminal 1")
        XCTAssertEqual(SessionTerminals.nextDefaultLabel(existingLabels: ["Terminal 1", "Terminal 3"]), "Terminal 2")
        XCTAssertEqual(SessionTerminals.nextDefaultLabel(existingLabels: ["Terminal 1", "Terminal 2"]), "Terminal 3")
        // Non-matching formats do not block numbering.
        XCTAssertEqual(SessionTerminals.nextDefaultLabel(existingLabels: ["Terminal 0", "Terminal -1", "Terminal 01", "Terminal +1", "Terminal two"]), "Terminal 1")
    }

    func testNextDefaultLabelConsidersAllSessionPanes() {
        let panes = [
            PaneInfo(paneID: "w1:p1", label: "Terminal 1", agent: "claude"),
            PaneInfo(paneID: "w1:p2", label: "Terminal 2"),
        ]
        XCTAssertEqual(SessionTerminals.nextDefaultLabel(in: panes), "Terminal 3")
    }

    // MARK: - Wire decoding via HerdrClient.listPanes()

    func testListPanesWireDecodingAndAgentSessionVariants() async throws {
        let json = #"""
        {"id":"1","result":{"type":"pane_list","panes":[
          {"pane_id":"w1:p1","terminal_id":"t1","workspace_id":"w1","tab_id":"tab1","agent":"claude","agent_session":{"source":"hook","agent":"claude","kind":"session_id","value":"s1"}},
          {"pane_id":"w1:p2","terminal_id":"t2","workspace_id":"w1","tab_id":"tab1","agent_session":{"source":"hook","agent":"codex","kind":"session_id","value":"s2"}},
          {"pane_id":"w1:p3","terminal_id":"t3","workspace_id":"w1","tab_id":"tab1","agent_session":"raw-session-id"},
          {"pane_id":"w1:p4","terminal_id":"t4","workspace_id":"w1","tab_id":"tab1","label":"logs","agent_session":null},
          {"pane_id":"w1:p5","terminal_id":"t5","workspace_id":"w1","tab_id":"tab1","agent_session":""},
          {"pane_id":"w1:p6","terminal_id":"t6","workspace_id":"w1","tab_id":"tab1"}
        ]}}
        """#
        let transport = RecordingTransport(reply: json)
        let panes = try await HerdrClient(transport: transport).listPanes()

        XCTAssertTrue(transport.lastRequest.contains(#""method":"pane.list""#))
        XCTAssertEqual(panes.count, 6)
        XCTAssertEqual(panes.map(\.hasAgentSession), [true, true, true, false, false, false])

        let terminals = SessionTerminals.list(from: panes)
        XCTAssertEqual(terminals.map(\.paneID), ["w1:p4", "w1:p5", "w1:p6"])
        XCTAssertEqual(terminals.map(\.label), ["logs", "Terminal", "Terminal"])
        XCTAssertEqual(terminals[0].terminalID, "t4")
        XCTAssertEqual(terminals[0].workspaceID, "w1")
        XCTAssertEqual(terminals[0].tabID, "tab1")
    }

    // MARK: - One-shot legacy migration

    func testLegacyV2MigrationRenamesOnlyEmptyLabelLivePanesAndDropsStore() throws {
        let v2JSON = #"""
        {
          "byHost": {
            "box.local:22": {
              "terminals": [
                {"id":"00000000-0000-0000-0000-000000000001","paneID":"w1:p1","label":"build logs","createdUnixMs":1000},
                {"id":"00000000-0000-0000-0000-000000000002","paneID":"w1:p2","label":"old name","createdUnixMs":2000},
                {"id":"00000000-0000-0000-0000-000000000003","paneID":"w1:p9","label":"gone pane","createdUnixMs":3000},
                {"id":"00000000-0000-0000-0000-000000000004","paneID":"w1:p3","label":"   ","createdUnixMs":4000}
              ]
            }
          }
        }
        """#
        let livePanes = [
            PaneInfo(paneID: "w1:p1", label: nil),
            PaneInfo(paneID: "w1:p2", label: "already named on server"),
            PaneInfo(paneID: "w1:p3", label: ""),
        ]

        let plan = SessionTerminals.planLegacyMigration(
            v2Data: Data(v2JSON.utf8),
            v1Data: nil,
            hostKey: "box.local:22",
            isDefaultSession: true,
            livePanes: livePanes
        )

        XCTAssertEqual(plan.renames, [.init(paneID: "w1:p1", label: "build logs")])
        XCTAssertNil(plan.updatedV2Data)
        XCTAssertTrue(plan.deleteV2Key)
        XCTAssertFalse(plan.deleteV1Key)
    }

    func testLegacyMigrationSkipsAgentPanesInV2AndV1() {
        let v2JSON = #"""
        {
          "byHost": {
            "box.local:22": {
              "terminals": [
                {"id":"00000000-0000-0000-0000-000000000001","paneID":"w1:p1","label":"Terminal 1","createdUnixMs":1000},
                {"id":"00000000-0000-0000-0000-000000000002","paneID":"w1:p2","label":"Terminal 2","createdUnixMs":2000},
                {"id":"00000000-0000-0000-0000-000000000003","paneID":"w1:p3","label":"Terminal 3","createdUnixMs":3000},
                {"id":"00000000-0000-0000-0000-000000000004","paneID":"w1:p4","label":"build logs","createdUnixMs":4000}
              ]
            }
          }
        }
        """#
        let livePanes = [
            PaneInfo(paneID: "w1:p1", label: nil, agent: "claude", hasAgentSession: true),
            PaneInfo(paneID: "w1:p2", label: nil, agent: "codex", hasAgentSession: false),
            PaneInfo(paneID: "w1:p3", label: nil, agent: nil, hasAgentSession: true),
            PaneInfo(paneID: "w1:p4", label: nil, agent: nil, hasAgentSession: false),
        ]

        let v2Plan = SessionTerminals.planLegacyMigration(
            v2Data: Data(v2JSON.utf8),
            v1Data: nil,
            hostKey: "box.local:22",
            isDefaultSession: true,
            livePanes: livePanes
        )
        XCTAssertEqual(v2Plan.renames, [.init(paneID: "w1:p4", label: "build logs")])
        XCTAssertTrue(v2Plan.deleteV2Key)

        let v1JSON = #"""
        {"terminals":[
          {"id":"00000000-0000-0000-0000-000000000001","paneID":"w1:p1","label":"Terminal 1","createdUnixMs":1000},
          {"id":"00000000-0000-0000-0000-000000000004","paneID":"w1:p4","label":"legacy shell","createdUnixMs":2000}
        ]}
        """#
        let v1Plan = SessionTerminals.planLegacyMigration(
            v2Data: nil,
            v1Data: Data(v1JSON.utf8),
            hostKey: "box.local:22",
            isDefaultSession: true,
            livePanes: livePanes
        )
        XCTAssertEqual(v1Plan.renames, [.init(paneID: "w1:p4", label: "legacy shell")])
        XCTAssertTrue(v1Plan.deleteV1Key)
    }

    func testLegacyV2MigrationPreservesOtherHostBucketsUntilLastMigrates() throws {
        let v2JSON = #"""
        {
          "byHost": {
            "host-a:22": {
              "terminals": [
                {"id":"00000000-0000-0000-0000-000000000001","paneID":"w1:p1","label":"alpha","createdUnixMs":1000}
              ]
            },
            "host-b:22": {
              "terminals": [
                {"id":"00000000-0000-0000-0000-000000000002","paneID":"w2:p1","label":"beta","createdUnixMs":2000}
              ]
            }
          }
        }
        """#
        let firstPlan = SessionTerminals.planLegacyMigration(
            v2Data: Data(v2JSON.utf8),
            v1Data: Data(#"{"terminals":[]}"#.utf8),
            hostKey: "host-a:22",
            isDefaultSession: true,
            livePanes: [PaneInfo(paneID: "w1:p1")]
        )
        XCTAssertEqual(firstPlan.renames, [.init(paneID: "w1:p1", label: "alpha")])
        XCTAssertNotNil(firstPlan.updatedV2Data)
        XCTAssertFalse(firstPlan.deleteV2Key)
        XCTAssertTrue(firstPlan.deleteV1Key)

        let secondPlan = SessionTerminals.planLegacyMigration(
            v2Data: firstPlan.updatedV2Data,
            v1Data: nil,
            hostKey: "host-b:22",
            isDefaultSession: true,
            livePanes: [PaneInfo(paneID: "w2:p1")]
        )
        XCTAssertEqual(secondPlan.renames, [.init(paneID: "w2:p1", label: "beta")])
        XCTAssertNil(secondPlan.updatedV2Data)
        XCTAssertTrue(secondPlan.deleteV2Key)
    }

    func testLegacyV1MigrationRunsOnDefaultSessionOnlyAndDropsKey() {
        let v1JSON = #"""
        {"terminals":[
          {"id":"00000000-0000-0000-0000-000000000001","paneID":"w1:p1","label":"legacy shell","createdUnixMs":1000}
        ]}
        """#
        let namedSessionPlan = SessionTerminals.planLegacyMigration(
            v2Data: nil,
            v1Data: Data(v1JSON.utf8),
            hostKey: "box.local:22#work",
            isDefaultSession: false,
            livePanes: [PaneInfo(paneID: "w1:p1")]
        )
        XCTAssertTrue(namedSessionPlan.renames.isEmpty)
        XCTAssertFalse(namedSessionPlan.deleteV1Key)

        let defaultSessionPlan = SessionTerminals.planLegacyMigration(
            v2Data: nil,
            v1Data: Data(v1JSON.utf8),
            hostKey: "box.local:22",
            isDefaultSession: true,
            livePanes: [PaneInfo(paneID: "w1:p1")]
        )
        XCTAssertEqual(defaultSessionPlan.renames, [.init(paneID: "w1:p1", label: "legacy shell")])
        XCTAssertTrue(defaultSessionPlan.deleteV1Key)
    }

    func testLegacyMigrationDropsCorruptPayloadsWithoutRetrying() {
        let plan = SessionTerminals.planLegacyMigration(
            v2Data: Data("not json".utf8),
            v1Data: Data("also broken".utf8),
            hostKey: "box.local:22",
            isDefaultSession: true,
            livePanes: [PaneInfo(paneID: "w1:p1")]
        )
        XCTAssertTrue(plan.renames.isEmpty)
        XCTAssertNil(plan.updatedV2Data)
        XCTAssertTrue(plan.deleteV2Key)
        XCTAssertTrue(plan.deleteV1Key)
    }

    // MARK: - HostKey canonicalization

    func testHostKeyCanonicalizationNormalizesCaseBracketsAndTrailingDot() {
        XCTAssertEqual(HostKey.canonical(host: "Example.COM.", port: 22), "example.com:22")
        XCTAssertEqual(HostKey.canonical(host: "[2001:DB8::1]", port: 2222), "2001:db8::1:2222")
        XCTAssertEqual(HostKey.canonical(host: " 10.0.0.1 ", port: 22), "10.0.0.1:22")
        XCTAssertNotEqual(HostKey.canonical(host: "a", port: 22), HostKey.canonical(host: "a", port: 2200))
    }
}
