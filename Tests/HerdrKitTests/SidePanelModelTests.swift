import XCTest
@testable import HerdrKit

final class SidePanelModelTests: XCTestCase {
    private let keyA = ChatToolsAgentKey(machine: "host-a#default", paneID: "w1:p1")
    private let keyB = ChatToolsAgentKey(machine: "host-a#default", paneID: "w1:p2")
    private let keyOtherHost = ChatToolsAgentKey(machine: "host-b#default", paneID: "w1:p1")

    private func sampleFile(
        id: String,
        title: String,
        path: String,
        kind: ChatFileKind = .pdf,
        namedAt: Int64 = 1_766_850_000_000
    ) -> ChatFile {
        ChatFile(
            id: id,
            title: title,
            path: path,
            kind: kind,
            mime: ChatFileKind.defaultMime(for: path),
            size: 12_340,
            namedAt: namedAt,
            exists: true,
            paneId: "w1:p1",
            hostId: "host-a#default"
        )
    }

    // MARK: - Tabs

    func testOpenFileDeduplicatesByPathAndSelectsExistingTab() {
        var state = SidePanelState()
        let report = sampleFile(id: "f1", title: "Shop report", path: "reports/shop.pdf")
        let site = sampleFile(id: "f2", title: "Website", path: "site/index.html", kind: .page)

        state.openFile(report)
        state.openFile(site)
        XCTAssertTrue(state.isOpen)
        XCTAssertEqual(state.tabs.count, 2)
        XCTAssertEqual(state.activeTab?.title, "Website")

        // Reopening the same path updates the existing tab instead of creating a duplicate.
        let updatedReport = sampleFile(id: "f1-new", title: "Shop report v2", path: "reports/shop.pdf")
        state.openFile(updatedReport)
        XCTAssertEqual(state.tabs.count, 2)
        XCTAssertEqual(state.activeTab?.title, "Shop report v2")
        XCTAssertEqual(state.tabs[0].title, "Shop report v2")
    }

    func testCloseActiveTabSelectsNeighborAndFallsBackToStartPageWhenEmpty() {
        var state = SidePanelState()
        let f1 = sampleFile(id: "f1", title: "First", path: "a.pdf")
        let f2 = sampleFile(id: "f2", title: "Second", path: "b.pdf")
        state.openFile(f1)
        state.openFile(f2)
        state.openTool(.terminal)
        XCTAssertEqual(state.tabs.map(\.title), ["First", "Second", "Terminal"])

        // Select middle tab and close it -> selects next ("Terminal").
        state.selectTab(state.tabs[1].id)
        state.closeTab(state.tabs[1].id)
        XCTAssertEqual(state.tabs.map(\.title), ["First", "Terminal"])
        XCTAssertEqual(state.activeTab?.title, "Terminal")

        // Close last tab -> selects previous ("First").
        state.closeTab(state.tabs[1].id)
        XCTAssertEqual(state.activeTab?.title, "First")

        // Close remaining tab -> returns to start page ("Made in this chat").
        state.closeTab(state.tabs[0].id)
        XCTAssertTrue(state.tabs.isEmpty)
        XCTAssertEqual(state.selection, .startPage)
        XCTAssertTrue(state.isStartPage)
    }

    func testTabCyclingAndBoundedCap() {
        var state = SidePanelState(maxTabs: 3)
        state.openFile(sampleFile(id: "1", title: "One", path: "1.pdf"))
        state.openFile(sampleFile(id: "2", title: "Two", path: "2.pdf"))
        state.openFile(sampleFile(id: "3", title: "Three", path: "3.pdf"))
        state.openFile(sampleFile(id: "4", title: "Four", path: "4.pdf"))

        XCTAssertEqual(state.tabs.count, 3)
        XCTAssertEqual(state.tabs.map(\.title), ["Two", "Three", "Four"])
        XCTAssertEqual(state.activeTab?.title, "Four")

        XCTAssertTrue(state.selectNextTab())
        XCTAssertEqual(state.activeTab?.title, "Two")
        XCTAssertTrue(state.selectPreviousTab())
        XCTAssertEqual(state.activeTab?.title, "Four")
    }

    func testApplyToolRequestOpensFileOrBuiltInTool() {
        var state = SidePanelState()
        state.applyToolRequest(
            PaneToolRequestEvent(paneID: "w1:p1", tool: "preview", path: "reports/q4.pdf", title: "Q4 report"),
            paneId: "w1:p1",
            hostId: "host-a#default",
            nowMs: 1_766_850_000_000
        )
        XCTAssertTrue(state.isOpen)
        XCTAssertEqual(state.activeTab?.title, "Q4 report")
        XCTAssertEqual(state.activeTab?.file?.kind, .pdf)

        state.applyToolRequest(
            PaneToolRequestEvent(paneID: "w1:p1", tool: "terminal"),
            paneId: "w1:p1",
            hostId: "host-a#default"
        )
        XCTAssertEqual(state.activeTab, .terminal)
    }

    // MARK: - Memory per agent

    func testMemoryIsolatesTabsWidthAndDetentPerAgentAndMachine() {
        var store = SidePanelMemoryStore()

        var stateA = SidePanelState()
        stateA.openFile(sampleFile(id: "r1", title: "Report", path: "report.pdf"))
        stateA.width = 440
        stateA.phoneDetent = .full
        store.save(stateA, for: keyA)

        var stateOtherHost = SidePanelState()
        stateOtherHost.openTool(.prompts)
        stateOtherHost.width = 360
        stateOtherHost.phoneDetent = .half
        store.save(stateOtherHost, for: keyOtherHost)

        XCTAssertTrue(store.hasFileTab("report.pdf", for: keyA))
        XCTAssertFalse(store.hasFileTab("report.pdf", for: keyOtherHost), "another agent's tab is not this one's")
        stateA.closeTab(stateA.tabs[0].id)
        store.save(stateA, for: keyA)
        XCTAssertFalse(store.hasFileTab("report.pdf", for: keyA), "a closed tab keeps no page running")
        stateA.openFile(sampleFile(id: "r1", title: "Report", path: "report.pdf"))
        store.save(stateA, for: keyA)

        // Unseen agent B starts closed on start page.
        let restoredB = store.restore(for: keyB, canDockSideBySide: true)
        XCTAssertFalse(restoredB.shouldShow)
        XCTAssertTrue(restoredB.state.tabs.isEmpty)

        // Agent A restores its exact tabs, width, and detent on wide screen.
        let restoredA = store.restore(for: keyA, canDockSideBySide: true)
        XCTAssertTrue(restoredA.shouldShow)
        XCTAssertEqual(restoredA.state.activeTab?.title, "Report")
        XCTAssertEqual(restoredA.state.width, 440)
        XCTAssertEqual(restoredA.state.phoneDetent, .full)

        // Narrow screen does not auto-cover chat, while preserving tabs, width and detent.
        let restoredANarrow = store.restore(for: keyA, canDockSideBySide: false)
        XCTAssertFalse(restoredANarrow.shouldShow)
        XCTAssertFalse(restoredANarrow.state.isOpen)
        XCTAssertEqual(restoredANarrow.state.activeTab?.title, "Report")
        XCTAssertEqual(restoredANarrow.state.width, 440)
        XCTAssertEqual(restoredANarrow.state.phoneDetent, .full)

        // Same paneID on another machine never collides.
        let restoredOther = store.restore(for: keyOtherHost, canDockSideBySide: true)
        XCTAssertTrue(restoredOther.shouldShow)
        XCTAssertEqual(restoredOther.state.activeTab, .prompts)
        XCTAssertEqual(restoredOther.state.width, 360)
    }

    func testMemoryLRUEvictionAndPrune() {
        var store = SidePanelMemoryStore(maxEntries: 2)
        var s1 = SidePanelState(); s1.openTool(.files)
        var s2 = SidePanelState(); s2.openTool(.prompts)
        var s3 = SidePanelState(); s3.openTool(.terminal)

        store.save(s1, for: keyA)
        store.save(s2, for: keyB)
        // Touch keyA so keyB becomes oldest.
        _ = store.restore(for: keyA, canDockSideBySide: true)
        store.save(s3, for: keyOtherHost)

        XCTAssertEqual(store.count, 2)
        XCTAssertNotNil(store.state(for: keyA))
        XCTAssertNil(store.state(for: keyB))
        XCTAssertNotNil(store.state(for: keyOtherHost))

        // Prune host-a with empty live set: removes keyA, leaves host-b intact.
        store.prune(machine: "host-a#default", livePaneIDs: [])
        XCTAssertNil(store.state(for: keyA))
        XCTAssertNotNil(store.state(for: keyOtherHost))
    }

    // MARK: - Fallback list extraction

    func testFallbackExtractsOnlyAgentRepliesDeduplicatesAndOrdersNewestFirst() throws {
        let json = """
        [
          {
            "id": "u1",
            "kind": "user",
            "author": "owner",
            "text": "Ignore user_upload.pdf and secret/.env please.",
            "ts_ms": 1000
          },
          {
            "id": "t1",
            "kind": "thinking",
            "text": "Internal thought referencing draft_notes.pdf should not appear.",
            "ts_ms": 1001
          },
          {
            "id": "s1",
            "kind": "step",
            "tool": "read",
            "intent": "Reading tool_only.csv",
            "status": "ok",
            "ts_ms": 1002
          },
          {
            "id": "r1",
            "kind": "reply",
            "final": true,
            "text": "I created [Orders December](reports/orders.xlsx) and saved `reports/shop.pdf`. External https://example.com/nope.pdf and ../escape.pdf must be skipped.",
            "ts_ms": 2000
          },
          {
            "id": "u2",
            "kind": "user",
            "author": "owner",
            "text": "Update the report and render a preview.",
            "ts_ms": 3000
          },
          {
            "id": "r2",
            "kind": "reply",
            "final": true,
            "text": "Updated [Shop report](reports/shop.pdf) and captured ![Hero preview](media/hero.png) plus `media/studio.mp4`.",
            "ts_ms": 4000
          }
        ]
        """
        let entries = try JSONDecoder().decode([TranscriptEntry].self, from: Data(json.utf8))
        let turns = TranscriptGrouping.turns(entries)

        let files = ChatFile.extractFromTurns(turns, paneId: "w1:p1", hostId: "host-a")
        let paths = files.map(\.path)

        // Never includes user prompt, thinking, tool step, external URL, or traversal.
        XCTAssertFalse(paths.contains("user_upload.pdf"))
        XCTAssertFalse(paths.contains("draft_notes.pdf"))
        XCTAssertFalse(paths.contains("tool_only.csv"))
        XCTAssertFalse(paths.contains("https://example.com/nope.pdf"))
        XCTAssertFalse(paths.contains("../escape.pdf"))

        // Deduplicated: reports/shop.pdf appears once, promoted to the newest turn with its newer label.
        XCTAssertEqual(paths.filter { $0 == "reports/shop.pdf" }.count, 1)
        XCTAssertEqual(files.first(where: { $0.path == "reports/shop.pdf" })?.title, "Shop report")

        // Newest turn's files come before older turn's files.
        XCTAssertEqual(Set(paths), Set(["reports/shop.pdf", "media/hero.png", "media/studio.mp4", "reports/orders.xlsx"]))
        XCTAssertEqual(paths.last, "reports/orders.xlsx")

        // Stable IDs for the same conversation and path.
        let filesAgain = ChatFile.extractFromTurns(turns, paneId: "w1:p1", hostId: "host-a")
        XCTAssertEqual(files.map(\.id), filesAgain.map(\.id))

        // Inferred kinds.
        XCTAssertEqual(files.first(where: { $0.path == "reports/shop.pdf" })?.kind, .pdf)
        XCTAssertEqual(files.first(where: { $0.path == "reports/orders.xlsx" })?.kind, .sheet)
        XCTAssertEqual(files.first(where: { $0.path == "media/hero.png" })?.kind, .image)
        XCTAssertEqual(files.first(where: { $0.path == "media/studio.mp4" })?.kind, .video)
    }

    func testSubtitleFormatting() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_766_850_000) // 2025-12-27 UTC
        let todayMs = Int64(now.timeIntervalSince1970 * 1000)
        let yesterdayMs = Int64(now.addingTimeInterval(-86_400).timeIntervalSince1970 * 1000)

        let pdfToday = sampleFile(id: "1", title: "Shop report", path: "shop.pdf", kind: .pdf, namedAt: todayMs)
        let sheetYesterday = sampleFile(id: "2", title: "Orders", path: "orders.xlsx", kind: .sheet, namedAt: yesterdayMs)

        XCTAssertEqual(pdfToday.startPageSubtitle(now: now, calendar: calendar), "PDF, today")
        XCTAssertEqual(sheetYesterday.startPageSubtitle(now: now, calendar: calendar), "Table, yesterday")
    }

    func testStreamLineDecoding() throws {
        let filesLine = #"{"event":"agent.files_changed","data":{"pane_id":"w1:p1","revision":7}}"#
        XCTAssertEqual(
            try SidePanelStreamLine.decode(filesLine),
            .filesChanged(AgentFilesChangedEvent(paneID: "w1:p1", revision: 7))
        )

        let toolLine = #"{"event":"pane.tool_requested","data":{"pane_id":"w1:p1","tool":"preview","path":"reports/shop.pdf"}}"#
        XCTAssertEqual(
            try SidePanelStreamLine.decode(toolLine),
            .toolRequested(PaneToolRequestEvent(paneID: "w1:p1", tool: "preview", path: "reports/shop.pdf"))
        )

        let startedLine = #"{"result":{"type":"subscription_started"}}"#
        XCTAssertEqual(try SidePanelStreamLine.decode(startedLine), .started)

        let unknownLine = #"{"event":"future.event","data":{}}"#
        XCTAssertEqual(try SidePanelStreamLine.decode(unknownLine), .other)
    }

    func testReopeningFileBumpsGenerationWhileTabSwitchDoesNot() {
        var state = SidePanelState()
        let plan = ChatFile.fromPath("plan.md", paneId: "w1:p1", hostId: "h1")
        let notes = ChatFile.fromPath("notes.md", paneId: "w1:p1", hostId: "h1")

        XCTAssertEqual(state.openGeneration(for: plan.id), 0)
        state.openFile(plan)
        XCTAssertEqual(state.openGeneration(for: plan.id), 1)

        // Switching to another tab and back must NOT bump the reopen generation.
        state.openFile(notes)
        let planTabID = SidePanelTab.file(plan).id
        state.selectTab(planTabID)
        XCTAssertEqual(state.openGeneration(for: plan.id), 1)

        // Explicitly reopening the same file bumps the generation so viewers reload fresh bytes.
        state.openFile(plan)
        XCTAssertEqual(state.openGeneration(for: plan.id), 2)

        // Closing the tab resets its tracked generation.
        state.closeTab(planTabID)
        XCTAssertEqual(state.openGeneration(for: plan.id), 0)
    }

    func testSidePanelRefusesSecretFiles() {
        var state = SidePanelState()
        for path in [".env", ".env.local", "id_rsa", ".ssh/id_ed25519", "tokens.json", "secrets.yaml"] {
            let file = ChatFile.fromPath(path, paneId: "w1:p1", hostId: "h1")
            state.openFile(file)
            XCTAssertTrue(state.tabs.isEmpty, "Secret file \(path) must not open as a tab")
            XCTAssertFalse(state.isOpen)
        }
    }

    func testMemoryStoreSnapshotRoundTripBoundsAndMachineRemoval() throws {
        var store = SidePanelMemoryStore(maxEntries: 4)
        let keyA = ChatToolsAgentKey(machine: "user@box:22#main", paneID: "w1:p1")
        let keyA2 = ChatToolsAgentKey(machine: "user@box:22#", paneID: "w1:p2")
        let keyB = ChatToolsAgentKey(machine: "user@other:22#main", paneID: "w1:p1")

        let report = ChatFile.fromPath("reports/q4.pdf", paneId: "w1:p1", hostId: "h1")
        var stateA = SidePanelState(
            isOpen: true,
            tabs: [.file(report), .browser, .terminal],
            selection: .tab(SidePanelTab.file(report).id),
            isFullSize: true,
            width: 420,
            phoneDetent: .full,
            browserRequestedURL: "http://127.0.0.1:9999/__herdr_start/secret-token",
            browserOpenedByAgent: "agent-x"
        )
        store.save(stateA, for: keyA)
        store.save(SidePanelState(isOpen: false, tabs: [.files], selection: .tab(SidePanelTab.files.id)), for: keyA2)
        store.save(SidePanelState(isOpen: true, tabs: [.prompts], selection: .tab(SidePanelTab.prompts.id)), for: keyB)

        let data = try XCTUnwrap(store.encodeSnapshot())
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("secret-token"), "Transient browser URLs/tokens must never be persisted")
        XCTAssertFalse(text.contains("agent-x"), "Transient agent banner must not be persisted")

        var restored = SidePanelMemoryStore(snapshotData: data, maxEntries: 4)
        let resA = restored.restore(for: keyA, canDockSideBySide: true)
        XCTAssertFalse(resA.shouldShow)
        XCTAssertFalse(resA.state.isOpen)
        XCTAssertFalse(resA.state.isFullSize)
        XCTAssertEqual(resA.state.width, 420)
        XCTAssertEqual(resA.state.phoneDetent, .full)
        XCTAssertEqual(resA.state.tabs.map(\.id), stateA.tabs.map(\.id))
        XCTAssertEqual(resA.state.selection, stateA.selection)
        XCTAssertNil(resA.state.browserRequestedURL)
        XCTAssertNil(resA.state.browserOpenedByAgent)

        // Removing machine "user@box:22" clears both "user@box:22#main" and "user@box:22#"
        // while keeping "user@other:22#main".
        restored.removeMachine(exactOrPrefix: "user@box:22")
        XCTAssertNil(restored.state(for: keyA))
        XCTAssertNil(restored.state(for: keyA2))
        XCTAssertNotNil(restored.state(for: keyB))

        // Byte cap evicts oldest entries cleanly.
        let tiny = try XCTUnwrap(store.encodeSnapshot(maxBytes: 20))
        XCTAssertLessThanOrEqual(tiny.count, 64)
        let emptyRestored = SidePanelMemoryStore(snapshotData: tiny, maxEntries: 4)
        XCTAssertEqual(emptyRestored.count, 0)
    }

    func testSnapshotRestoreNeverOpensPanelByItselfAndDropsEncodedSecretTabs() throws {
        var store = SidePanelMemoryStore(maxEntries: 4)
        let key = ChatToolsAgentKey(machine: "user@box:22#main", paneID: "w1:p1")
        let report = ChatFile.fromPath("reports/q4.pdf", paneId: "w1:p1", hostId: "h1")
        let encodedSecret = ChatFile.fromPath("secrets%2Ejson", paneId: "w1:p1", hostId: "h1")
        let state = SidePanelState(
            isOpen: true,
            tabs: [.file(report), .file(encodedSecret), .browser],
            selection: .tab(SidePanelTab.file(report).id),
            width: 420,
            phoneDetent: .full
        )
        store.save(state, for: key)

        let data = try XCTUnwrap(store.encodeSnapshot())
        var restored = SidePanelMemoryStore(snapshotData: data, maxEntries: 4)
        let res = restored.restore(for: key, canDockSideBySide: true)
        // Must NEVER open the panel by itself after restart, even on wide screens.
        XCTAssertFalse(res.shouldShow)
        XCTAssertFalse(res.state.isOpen)
        // Tabs and active selection stay remembered, minus the percent-encoded secret file.
        XCTAssertEqual(res.state.tabs.map(\.id), [SidePanelTab.file(report).id, SidePanelTab.browser.id])
        XCTAssertEqual(res.state.selection, .tab(SidePanelTab.file(report).id))
        XCTAssertNil(res.state.browserRequestedURL)
        XCTAssertNil(res.state.browserRequestedSite)
    }
}
