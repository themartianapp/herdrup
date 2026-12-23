import XCTest
@testable import HerdrKit

final class ChatToolsMemoryTests: XCTestCase {
    private let keyA = ChatToolsAgentKey(machine: "host-a#default", paneID: "w9:p1")
    private let keyB = ChatToolsAgentKey(machine: "host-a#default", paneID: "w9:p3")
    private let keyMachineB = ChatToolsAgentKey(machine: "host-b#default", paneID: "w9:p1")

    func testRestoresTabAndTerminalPerAgentWhileOtherAgentStaysClosed() {
        var store = ChatToolsMemoryStore()
        store.setUserTab(.terminal, for: keyA)
        store.setSelectedTerminal("w9:p21", for: keyA)

        // Agent B was never opened: stays closed with Agent terminal.
        let planB = store.restore(for: keyB, canDockSideBySide: true, hasPreviewContent: false)
        XCTAssertNil(planB.visibleTab)
        XCTAssertNil(planB.lastTab)
        XCTAssertNil(planB.selectedTerminalPaneID)

        // Returning to Agent A restores Terminal tab and the exact shell.
        let planA = store.restore(for: keyA, canDockSideBySide: true, hasPreviewContent: false)
        XCTAssertEqual(planA.visibleTab, .terminal)
        XCTAssertEqual(planA.lastTab, .terminal)
        XCTAssertEqual(planA.selectedTerminalPaneID, "w9:p21")
    }

    func testOnlyExplicitUserCloseForgetsOpenTab() {
        var store = ChatToolsMemoryStore()
        store.setUserTab(.prompts, for: keyA)
        store.setSelectedTerminal("w9:p21", for: keyA)

        // Narrow layout restore hides visibly without forgetting the remembered open tab.
        let narrow = store.restore(for: keyA, canDockSideBySide: false, hasPreviewContent: false)
        XCTAssertNil(narrow.visibleTab)
        XCTAssertEqual(narrow.lastTab, .prompts)
        XCTAssertEqual(narrow.selectedTerminalPaneID, "w9:p21")

        // Back to wide layout: still remembers Prompts.
        let wide = store.restore(for: keyA, canDockSideBySide: true, hasPreviewContent: false)
        XCTAssertEqual(wide.visibleTab, .prompts)
        XCTAssertEqual(wide.selectedTerminalPaneID, "w9:p21")

        // Explicit user close (X / toggle) forgets openTab so returning stays closed.
        store.setUserTab(nil, for: keyA)
        let afterClose = store.restore(for: keyA, canDockSideBySide: true, hasPreviewContent: false)
        XCTAssertNil(afterClose.visibleTab)
        XCTAssertNil(afterClose.lastTab)
        // Terminal choice is preserved for when the user reopens the panel.
        XCTAssertEqual(afterClose.selectedTerminalPaneID, "w9:p21")
    }

    func testMissingTerminalFallsBackQuietlyOnlyAfterAuthoritativeListLoad() throws {
        var store = ChatToolsMemoryStore()
        let router = SideTerminalKeyRouter()
        let agent = try JSONDecoder().decode(
            AgentInfo.self,
            from: Data(#"{"pane_id":"w9:p1","name":"herdr-app","agent":"omp","agent_status":"idle"}"#.utf8)
        )
        store.setUserTab(.terminal, for: keyA)
        store.setSelectedTerminal("w9:p21", for: keyA)

        // List still pending: keep choice, do not drop it, and keys stay disabled (never go to agent).
        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .pending), .awaitingList("w9:p21"))
        XCTAssertEqual(store.entry(for: keyA)?.selectedTerminalPaneID, "w9:p21")
        let pendingTarget = router.target(
            selectedShellPaneID: "w9:p21",
            resolvedShellPaneID: nil,
            shellExited: false,
            agentPaneID: "w9:p1",
            agent: agent,
            actsAsGuest: false
        )
        XCTAssertEqual(pendingTarget, .unavailable)
        XCTAssertFalse(router.isInputEnabled(target: pendingTarget, agentInputBusy: false))

        // List load failed without knowing the shell: still keep choice, keys stay disabled.
        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .failed(known: ["w9:p22"])), .awaitingList("w9:p21"))
        XCTAssertEqual(store.entry(for: keyA)?.selectedTerminalPaneID, "w9:p21")

        // List load failed but shell was already in known list: still usable.
        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .failed(known: ["w9:p21"])), .shell("w9:p21"))

        // Authoritative list arrives with shell still present: resolves to shell.
        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .loaded(["w9:p21", "w9:p22"])), .shell("w9:p21"))

        // Authoritative list arrives and shell is gone: falls back quietly to Agent, toolbar stays open.
        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .loaded(["w9:p22"])), .fellBackToAgent)
        XCTAssertNil(store.entry(for: keyA)?.selectedTerminalPaneID)
        XCTAssertEqual(store.entry(for: keyA)?.openTab, .terminal)
        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .loaded(["w9:p22"])), .agent)
    }

    func testUnsupportedListFallsBackToAgentWhileKeepingToolbarOpen() {
        var store = ChatToolsMemoryStore()
        store.setUserTab(.terminal, for: keyA)
        store.setSelectedTerminal("w9:p21", for: keyA)

        XCTAssertEqual(store.resolveTerminal(for: keyA, listState: .unsupported), .fellBackToAgent)
        XCTAssertNil(store.entry(for: keyA)?.selectedTerminalPaneID)
        XCTAssertEqual(store.entry(for: keyA)?.openTab, .terminal)
    }

    func testActiveOnScreenShellDisappearingStaysUnavailableInsteadOfRetargetingAgent() {
        var store = ChatToolsMemoryStore()
        store.setUserTab(.terminal, for: keyA)
        store.setSelectedTerminal("w9:p21", for: keyA)

        // Shell is resolved on screen first.
        XCTAssertEqual(
            store.resolveTerminal(for: keyA, listState: .loaded(["w9:p21"]), allowFallbackToAgent: true),
            .shell("w9:p21")
        )

        // Later pane.list drops w9:p21 (e.g. user started an agent in that shell).
        // Because it was already resolved on screen, it must stay unavailable — never
        // silently switching back to the conversation's agent.
        XCTAssertEqual(
            store.resolveTerminal(for: keyA, listState: .loaded(["w9:p22"]), allowFallbackToAgent: false),
            .unavailable("w9:p21")
        )
        XCTAssertEqual(store.entry(for: keyA)?.selectedTerminalPaneID, "w9:p21")

        // Same for .unsupported while active on screen.
        XCTAssertEqual(
            store.resolveTerminal(for: keyA, listState: .unsupported, allowFallbackToAgent: false),
            .unavailable("w9:p21")
        )
        XCTAssertEqual(store.entry(for: keyA)?.selectedTerminalPaneID, "w9:p21")
    }

    func testPreviewTabRestoresOnlyWhenPaneHasPreviewContent() {
        var store = ChatToolsMemoryStore()
        store.setUserTab(.preview, for: keyA)

        // Evicted/fresh pane with no loaded preview content: do not open empty Preview tab.
        let empty = store.restore(for: keyA, canDockSideBySide: true, hasPreviewContent: false)
        XCTAssertNil(empty.visibleTab)
        XCTAssertEqual(empty.lastTab, .preview)

        // Kept-alive pane with loaded document/media: restores Preview directly.
        let populated = store.restore(for: keyA, canDockSideBySide: true, hasPreviewContent: true)
        XCTAssertEqual(populated.visibleTab, .preview)
        XCTAssertEqual(populated.lastTab, .preview)
    }

    func testKeysIsolateSamePaneIDAcrossMachinesAndPruneOnlyGoneAgentsOnTargetMachine() {
        var store = ChatToolsMemoryStore()
        store.setUserTab(.files, for: keyA)
        store.setUserTab(.terminal, for: keyB)
        store.setUserTab(.prompts, for: keyMachineB)
        store.setSelectedTerminal("w9:p99", for: keyMachineB)

        // Same paneID ("w9:p1") on two machines never mixes.
        XCTAssertEqual(store.restore(for: keyA, canDockSideBySide: true, hasPreviewContent: false).visibleTab, .files)
        let machineB = store.restore(for: keyMachineB, canDockSideBySide: true, hasPreviewContent: false)
        XCTAssertEqual(machineB.visibleTab, .prompts)
        XCTAssertEqual(machineB.selectedTerminalPaneID, "w9:p99")

        // Prune host-a#default where only w9:p1 is live: w9:p3 is forgotten, host-b#default is untouched.
        store.prune(machine: "host-a#default", livePaneIDs: ["w9:p1"])
        XCTAssertNotNil(store.entry(for: keyA))
        XCTAssertNil(store.entry(for: keyB))
        XCTAssertNotNil(store.entry(for: keyMachineB))

        // Protected front pane is kept even if absent from livePaneIDs.
        store.prune(machine: "host-a#default", livePaneIDs: [], keeping: "w9:p1")
        XCTAssertNotNil(store.entry(for: keyA))
    }

    func testStoreIsBoundedWithLRUEviction() {
        var store = ChatToolsMemoryStore(maxEntries: 2)
        let k1 = ChatToolsAgentKey(machine: "m", paneID: "p1")
        let k2 = ChatToolsAgentKey(machine: "m", paneID: "p2")
        let k3 = ChatToolsAgentKey(machine: "m", paneID: "p3")

        store.setUserTab(.files, for: k1)
        store.setUserTab(.prompts, for: k2)
        // Touch k1 via restore so k2 becomes the oldest.
        _ = store.restore(for: k1, canDockSideBySide: true, hasPreviewContent: false)
        store.setUserTab(.terminal, for: k3)

        XCTAssertEqual(store.count, 2)
        XCTAssertNotNil(store.entry(for: k1))
        XCTAssertNil(store.entry(for: k2))
        XCTAssertNotNil(store.entry(for: k3))
    }
}
