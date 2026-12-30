import UIKit
import XCTest

final class ChatUXSmokeTests: XCTestCase {
    private func launch(failingRefresh: Bool = false, pendingQuestion: Bool = false, large: Bool = false,
                        copyFixture: Bool = false, plan: String = "", mermaid: Bool = false, svg: Bool = false,
                        longSession: Bool = false, subagents: Bool = false, reviews: Bool = false,
                        environment: [String: String] = [:]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication.reused(mock: "chatview", environment: [
            "HERDR_STEADY_CARET": "1", "HERDR_MOCK_STILL": "1", "HERDR_CHAT_UX_SMOKE": "1",
            "HERDR_CHAT_UX_FAIL_REFRESH": failingRefresh ? "1" : "0",
            "HERDR_CHAT_UX_PENDING_QUESTION": pendingQuestion ? "1" : "0",
            "HERDR_CHAT_UX_LARGE": large ? "1" : "0",
            "HERDR_CHAT_UX_COPY": copyFixture ? "1" : "0",
            "HERDR_CHAT_UX_PLAN": plan,
            "HERDR_CHAT_UX_MERMAID": mermaid ? "1" : "0",
            "HERDR_CHAT_UX_SVG": svg ? "1" : "0",
            "HERDR_CHAT_UX_LONG_SESSION": longSession ? "1" : "0",
            "HERDR_CHAT_UX_SUBAGENTS": subagents ? "1" : "0",
            "HERDR_CHAT_UX_REVIEWS": reviews ? "1" : "0"
        ].merging(environment) { _, new in new }, acrossConfigurations: true)
        let agent = app.staticTexts["herdr-app"].firstMatch
        if !agent.exists {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            if idle.exists(within: 5) { idle.tapToExpand() }
        }
        XCTAssertTrue(agent.exists(within: 12), app.debugDescription)
        agent.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 12), app.debugDescription)
        return app
    }

    private func record(_ app: XCUIApplication, _ name: String, fullScreen: Bool = false) {
        // After rotating iPad, the app's capture can still use the portrait crop.
        let image = XCTAttachment(screenshot: fullScreen ? XCUIScreen.main.screenshot() : app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func dismissTextSizeMenu(_ app: XCUIApplication) {
        if app.menuEntry("terminal-font-increase", label: "Increase").exists {
            app.descendants(matching: .any)["chat-view"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.4)).tap()
        }
    }

    /// The space between the model label, the transcript's last line, and the composer card.
    /// At the tail nothing scrolls under the composer, so no fade-sized spacer pads it.
    private func tailGap(_ app: XCUIApplication) -> CGFloat {
        let composer = app.descendants(matching: .any)["composer-card"].firstMatch
        XCTAssertTrue(composer.exists, app.debugDescription)
        // The status line, where the chat shows one, sits between the last line and the composer.
        let statusLine = app.buttons["chat-status-line"]
        let below = statusLine.exists ? statusLine : composer
        return below.frame.minY - app.staticTexts["chat-model"].frame.maxY
    }

    private func assertTailGap(_ app: XCUIApplication, _ moment: String) {
        var gap = tailGap(app)
        _ = poll(3, every: 0.3) {
            gap = tailGap(app)
            return gap >= 0 && gap <= 32
        }
        XCTAssertGreaterThanOrEqual(gap, 0, "\(moment): the model label must sit above the composer")
        XCTAssertLessThanOrEqual(gap, 32, "\(moment): at most about 20 pt between the model label and the composer")
    }

    /// Opens a built-in side-panel tool (`files`, `prompts`, `terminal`) either by selecting its
    /// existing tab pill or by choosing it from the "Made in this chat" start page (`+`).
    private func openSidePanelTool(_ id: String, in app: XCUIApplication) {
        let tab = app.buttons["side-panel-tab-tool:" + id].firstMatch
        if tab.exists {
            tab.tap()
            return
        }
        let row = app.buttons["side-panel-open-" + id].firstMatch
        if !row.exists(within: 2) {
            let plus = app.buttons["side-panel-plus"].firstMatch
            XCTAssertTrue(plus.exists(within: 5), "Missing side-panel-plus button:\n\(app.debugDescription)")
            plus.tap()
        }
        XCTAssertTrue(row.exists(within: 5), "Missing side-panel-open-\(id) row:\n\(app.debugDescription)")
        row.tap()
    }

    func testChatToolsKeepTheConversationAndReuseWithoutSending() {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if wide {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: ["HERDR_CHAT_UX_TOOLS": "1", "HERDR_CHAT_UX_STATIC": "1"])
        let chat = element(app, "chat-view")
        let toggle = app.buttons["chat-tools-toggle"]
        let draft = app.textViews["terminal-reply-input"]
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12))
        let initialWidth = chat.frame.width
        toggle.tap()
        openSidePanelTool("files", in: app)
        let file = app.buttons["Reports/Release.md"].firstMatch
        XCTAssertTrue(file.exists(within: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["OtherAgent.md"].exists)
        XCTAssertFalse(app.buttons["RemoteHost.md"].exists)
        if wide {
            let handle = element(app, "chat-tools-resize")
            XCTAssertTrue(handle.exists(within: 5))
            let panel = element(app, "chat-tools-panel")
            let width = panel.frame.width
            let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: -60, dy: 0)))
            XCTAssertTrue(poll(4, every: 0.1) { panel.frame.width > width + 15 })
            handle.doubleTap()
        }
        record(app, "Chat tools - conversation files", fullScreen: true)
        // 5C: Files tab supports Grid and List views.
        let listToggle = app.buttons["chat-tools-files-view-list"].firstMatch
        let gridToggle = app.buttons["chat-tools-files-view-grid"].firstMatch
        XCTAssertTrue(listToggle.exists(within: 5), app.debugDescription)
        listToggle.tap()
        XCTAssertTrue(listToggle.isSelected)
        gridToggle.tap()
        XCTAssertTrue(gridToggle.isSelected)
        file.tap()
        XCTAssertTrue(app.staticTexts["Release notes"].firstMatch.exists(within: 5), app.debugDescription)
        // Single top tab row holds the open file tab; Markdown preview keeps its quiet footer, never browser controls.
        let fileTab = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "side-panel-tab-file:")).firstMatch
        XCTAssertTrue(fileTab.exists(within: 5), app.debugDescription)
        XCTAssertTrue(element(app, "chat-preview-footer").exists(within: 5), app.debugDescription)
        XCTAssertFalse(element(app, "chat-preview-browser-bar").exists)
        if wide && initialWidth >= 600 {
            XCTAssertTrue(chat.exists)
            XCTAssertLessThanOrEqual(chat.frame.maxX, element(app, "chat-tools-panel").frame.minX + 1)
        } else {
            XCTAssertFalse(draft.isHittableOnScreen, "The covered draft must not intercept touches")
        }
        record(app, "Chat tools - document", fullScreen: true)
        app.buttons["Raw"].firstMatch.tap()
        XCTAssertTrue(element(app, "chat-preview-source").exists(within: 5))
        // HTML preview gets browser controls; iPhone hides the viewport toggle.
        openSidePanelTool("files", in: app)
        let htmlFile = app.buttons["Preview.html"].firstMatch
        XCTAssertTrue(htmlFile.exists(within: 8), app.debugDescription)
        htmlFile.tap()
        XCTAssertTrue(element(app, "chat-preview-browser-bar").exists(within: 5), app.debugDescription)
        if !wide {
            XCTAssertFalse(element(app, "chat-preview-viewport-toggle").exists,
                           "iPhone must not show the phone/desktop viewport toggle")
        }
        openSidePanelTool("terminal", in: app)
        XCTAssertTrue(element(app, "terminal-surface").exists(within: 5))
        let sideKeys = element(app, "chat-tool-terminal-keys")
        XCTAssertTrue(sideKeys.exists(within: 5), app.debugDescription)
        record(app, "Chat tools - terminal", fullScreen: true)
        let create = app.buttons["chat-tool-terminal-new"]
        let copy = app.buttons["chat-tool-terminal-copy-pane-id"]
        XCTAssertTrue(create.exists(within: 5))
        let original = copy.label
        create.tap()
        XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label != original })
        let first = copy.label
        create.tap()
        XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label != first && copy.label != original })
        app.buttons["chat-tool-terminal-picker"].tap()
        app.menuEntry("chat-tool-terminal-tab-w9:p21", label: "Terminal 1").tap()
        XCTAssertTrue(poll(5, every: 0.1) { copy.label == first })
        let shellSurface = element(app, "chat-tool-shell-terminal-surface")
        XCTAssertTrue(shellSurface.exists(within: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(sideKeys.frame.minY, shellSurface.frame.maxY - 2,
                                    "Side key row must sit below the shared shell, not cover it")
        sideKeys.buttons["Escape"].firstMatch.tap()
        sideKeys.buttons["Enter"].firstMatch.tap()
        let sends = element(app, "chat-ux-terminal-sends")
        XCTAssertTrue(poll(5, every: 0.1) {
            sends.label.contains("pane.send_text:w9:p21:1b") && sends.label.contains("pane.send_text:w9:p21:0d")
        }, "Expected Escape and Enter on shell w9:p21, got: \(sends.label)")
        XCTAssertFalse(sends.label.contains("w9:p1"),
                       "Shell keys must never reach the agent pane: \(sends.label)")
        XCTAssertFalse(sends.label.contains("agent.prompt"),
                       "Side Return must never submit a chat prompt: \(sends.label)")
        if wide {
            let panel = element(app, "chat-tools-panel")
            selectAgent("llm-opt", in: app)
            XCTAssertTrue(panel.gone(within: 5), "Agent B must keep its own closed toolbar state")
            selectAgent("herdr-app", in: app)
            XCTAssertTrue(panel.exists(within: 5), "Returning to Agent A must keep the side panel open")
            XCTAssertTrue(app.buttons["side-panel-tab-tool:terminal"].firstMatch.isSelected)
            XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label == first },
                          "Returning to Agent A must keep the selected shell \(first), got \(copy.label)")
        }
        record(app, "Chat tools - shared shell", fullScreen: true)
        openSidePanelTool("prompts", in: app)
        let reuse = app.buttons.matching(NSPredicate(format: "label == %@", "Add to draft")).firstMatch
        XCTAssertTrue(reuse.exists(within: 8), app.debugDescription)
        record(app, "Chat tools - prompts", fullScreen: true)
        reuse.tap()
        let close = app.buttons["chat-tools-close"]
        if close.exists { close.tap() }
        XCTAssertTrue(draft.exists(within: 5))
        XCTAssertEqual(draft.value as? String, "Check typography and wrapped tables.")
        XCTAssertTrue(poll(5, every: 0.1) { abs(chat.frame.width - initialWidth) < 1 })
    }

    func testSideTerminalKeysRouteToSelectedShellAndPreserveDraft() {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if wide {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: ["HERDR_CHAT_UX_TOOLS": "1", "HERDR_CHAT_UX_STATIC": "1"])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12), app.debugDescription)

        let draft = app.textViews["terminal-reply-input"]
        XCTAssertTrue(draft.exists(within: 5), app.debugDescription)
        draft.tap()
        draft.typeText("keep this draft")
        XCTAssertEqual(draft.value as? String, "keep this draft")

        app.buttons["chat-tools-toggle"].tap()
        openSidePanelTool("terminal", in: app)

        let agentSurface = element(app, "terminal-surface")
        XCTAssertTrue(agentSurface.exists(within: 5), app.debugDescription)
        let keys = element(app, "chat-tool-terminal-keys")
        XCTAssertTrue(keys.exists(within: 5), app.debugDescription)
        let esc = keys.buttons["Escape"].firstMatch
        let enter = keys.buttons["Enter"].firstMatch
        XCTAssertTrue(esc.exists(within: 5), app.debugDescription)
        XCTAssertTrue(enter.exists(within: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(keys.frame.minY, agentSurface.frame.maxY - 2,
                                    "Side key row must sit below the agent terminal, not cover it")
        record(app, wide ? "Side terminal keys - iPad agent" : "Side terminal keys - iPhone agent", fullScreen: true)

        let create = app.buttons["chat-tool-terminal-new"]
        let copy = app.buttons["chat-tool-terminal-copy-pane-id"]
        XCTAssertTrue(create.exists(within: 5), app.debugDescription)
        let agentCopyLabel = copy.label
        create.tap()
        XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label != agentCopyLabel }, app.debugDescription)
        let shellSurface = element(app, "chat-tool-shell-terminal-surface")
        XCTAssertTrue(shellSurface.exists(within: 5), app.debugDescription)
        XCTAssertTrue(esc.waitForHittable(timeout: 5), app.debugDescription)
        XCTAssertTrue(enter.waitForHittable(timeout: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(keys.frame.minY, shellSurface.frame.maxY - 2,
                                    "Side key row must sit below the shared shell, not cover it")

        esc.tap()
        enter.tap()

        let sends = element(app, "chat-ux-terminal-sends")
        XCTAssertTrue(poll(5, every: 0.1) {
            sends.label.contains("pane.send_text:w9:p21:1b") && sends.label.contains("pane.send_text:w9:p21:0d")
        }, "Expected Escape and Enter on shell w9:p21, got: \(sends.label)")
        XCTAssertFalse(sends.label.contains("w9:p1"),
                       "Shell keys must never reach the agent pane: \(sends.label)")
        XCTAssertFalse(sends.label.contains("agent.prompt"),
                       "Side Return must never submit the chat reply: \(sends.label)")
        record(app, wide ? "Side terminal keys - iPad shell" : "Side terminal keys - iPhone shell", fullScreen: true)

        if !wide {
            let close = app.buttons["chat-tools-close"]
            if close.exists { close.tap() }
        }
        XCTAssertTrue(draft.exists(within: 5), app.debugDescription)
        XCTAssertEqual(draft.value as? String, "keep this draft",
                       "Side terminal Return must leave the chat reply draft intact")
    }

    func testTerminalToolbarScopesToAgentAndTogglesShowAll() {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if wide {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: [
            "HERDR_CHAT_UX_TOOLS": "1",
            "HERDR_CHAT_UX_STATIC": "1",
            "HERDR_CHAT_UX_SCOPED_TERMINALS": "1",
        ])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12), app.debugDescription)

        app.buttons["chat-tools-toggle"].tap()
        openSidePanelTool("terminal", in: app)

        let picker = app.buttons["chat-tool-terminal-picker"]
        XCTAssertTrue(picker.exists(within: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["chat-tool-terminal-scope-toggle"].exists,
                       "Show all must live inside the dropdown, not as a separate toolbar row")

        // Open dropdown: belonging terminals in main part, others absent, Show all (2) submenu present.
        picker.tap()
        XCTAssertTrue(app.menuEntry("chat-tool-terminal-tab-w9:p11", label: "Herdr Shell").exists(within: 5),
                      app.debugDescription)
        XCTAssertTrue(app.menuEntry("chat-tool-terminal-tab-w9:p12", label: "Subdir Shell").exists(within: 3),
                      app.debugDescription)
        XCTAssertFalse(app.menuEntry("chat-tool-terminal-tab-w9:p13", label: "Sibling Shell").exists,
                       "Sibling-prefix terminal must be absent from main dropdown")
        XCTAssertFalse(app.menuEntry("chat-tool-terminal-tab-w9:p14", label: "Other Repo").exists,
                       "Other-repo terminal must be absent from main dropdown")
        let showAllSubmenu = app.menuEntry("chat-tool-terminal-menu-show-all", label: "Show all (2)")
        XCTAssertTrue(showAllSubmenu.exists(within: 3), app.debugDescription)
        record(app, wide ? "Toolbar scope - iPad menu" : "Toolbar scope - iPhone menu", fullScreen: true)

        // Open Show all (2) submenu: both hidden terminals are listed.
        showAllSubmenu.tap()
        XCTAssertTrue(app.menuEntry("chat-tool-terminal-tab-w9:p13", label: "Sibling Shell").exists(within: 5),
                      app.debugDescription)
        let outsider = app.menuEntry("chat-tool-terminal-tab-w9:p14", label: "Other Repo")
        XCTAssertTrue(outsider.exists(within: 3), app.debugDescription)
        record(app, wide ? "Toolbar scope - iPad showall" : "Toolbar scope - iPhone showall", fullScreen: true)

        // Choose one from Show all: it is shown and now appears in the main part.
        outsider.tap()
        let copy = app.buttons["chat-tool-terminal-copy-pane-id"]
        XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label.contains("w9:p14") },
                      "Expected selected outsider w9:p14, got: \(copy.label)")

        picker.tap()
        XCTAssertTrue(app.menuEntry("chat-tool-terminal-tab-w9:p14", label: "Other Repo").exists(within: 5),
                      "Selected outsider must now appear in the main part of the dropdown")
        XCTAssertFalse(app.menuEntry("chat-tool-terminal-tab-w9:p13", label: "Sibling Shell").exists,
                       "Unselected outsider must remain inside Show all submenu")
        XCTAssertTrue(app.menuEntry("chat-tool-terminal-menu-show-all", label: "Show all (1)").exists(within: 3),
                      "Submenu count must drop to 1 after selecting one outsider")
        app.menuEntry("chat-tool-terminal-tab-w9:p14", label: "Other Repo").tap()
    }

    private func selectAgent(_ name: String, in app: XCUIApplication) {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if !wide {
            let back = app.buttons["Back"].firstMatch
            if back.exists(within: 3) { back.tap() }
        }
        let row = app.staticTexts[name].firstMatch
        if !row.exists(within: 3) {
            let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
            if idle.exists(within: 3) { idle.tapToExpand() }
        }
        XCTAssertTrue(row.exists(within: 8), "Expected agent \(name) in list:\n\(app.debugDescription)")
        row.tap()
    }

    /// Picks the front pane's `chat-tools-toggle` button when kept-alive panes are mounted
    /// behind it.
    private func tapFrontToolsToggle(in app: XCUIApplication) {
        var target: XCUIElement?
        _ = poll(5, every: 0.1) {
            let matches = app.buttons.matching(identifier: "chat-tools-toggle").allElementsBoundByIndex
            if let visible = matches.first(where: { $0.isHittableOnScreen }) {
                target = visible
                return true
            }
            return false
        }
        let button = target ?? app.buttons["chat-tools-toggle"].firstMatch
        XCTAssertTrue(button.exists(within: 5), app.debugDescription)
        button.tap()
    }

    private func isOut(_ panel: XCUIElement) -> Bool {
        panel.exists && panel.frameOnScreen.map { $0.width >= 300 } == true
    }

    /// Waits for this agent's chat, not one kept open behind it, to be in front and at rest: it
    /// slides in for a quarter of a second, and a press meanwhile falls beside its buttons.
    private func waitForChat(_ name: String, in app: XCUIApplication) {
        let header = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "\(name) · "))
        XCTAssertTrue(poll(20, every: 0.1) { header.allElementsBoundByIndex.contains { $0.isHittableOnScreen } },
                      "\(name) is not in front:\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 0.6)
    }

    /// The button beside Chat | Terminal brings the panel out on iPad in either orientation, with
    /// the agent list shown or put away, with the app's real motion, more than once (owner
    /// 2026-12-29: "pressing the right toolbar icon in chatview does nothing").
    func testRightToolbarComesOutInEveryIPadLayout() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad layouts") }
        rotated = true
        var missing: [String] = []
        for (orientation, name) in [(UIDeviceOrientation.portrait, "portrait"), (.landscapeLeft, "landscape")] {
            XCUIDevice.shared.orientation = orientation
            let app = launch(environment: ["HERDR_NO_ANIMATIONS": "0", "HERDR_CHAT_UX_TOOLS": "1"])
            waitForChat("herdr-app", in: app)
            let panel = element(app, "chat-tools-panel")
            for list in ["list as opened", "list toggled"] {
                if list == "list toggled" {
                    if let hide = app.sidebarToggle("Hide sidebar") { hide.tap() } else { app.showSidebarIfHidden() }
                    app.dismissOverlaySidebar()
                }
                for press in 1...2 {
                    let place = "\(name), \(list), press \(press)"
                    tapFrontToolsToggle(in: app)
                    let out = poll(5, every: 0.2) { isOut(panel) }
                    record(app, "Right toolbar - \(place)", fullScreen: true)
                    guard out else { missing.append(place + ": " + (panel.exists ? "\(panel.frame)" : "no panel")); continue }
                    app.buttons["chat-tools-close"].firstMatch.tap()
                    if !panel.gone(within: 5) { missing.append(place + ": does not close") }
                }
            }
        }
        XCTAssertEqual(missing, [])
    }

    /// The way an iPad is used: a long chat, and another one kept open behind it. The panel comes
    /// out of one press in each.
    func testRightToolbarComesOutInALongChatAndASecondOne() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad layouts") }
        // Sideways the agents stay beside the chat, to switch between two.
        XCUIDevice.shared.orientation = .landscapeLeft
        rotated = true
        let app = launch(longSession: true, environment: ["HERDR_NO_ANIMATIONS": "0", "HERDR_CHAT_UX_TOOLS": "1"])
        let panel = element(app, "chat-tools-panel")
        var missing: [String] = []
        // Read while one chat is open: with a second one kept open behind it, XCTest can report the
        // button 80 points off and press Terminal beside it (run 52731180322). It stands in the
        // same place in both.
        var spot: CGPoint?
        func press(_ place: String) {
            let button = app.buttons.matching(identifier: "chat-tools-toggle").allElementsBoundByIndex
                .first { $0.isHittableOnScreen }
            guard let button else { missing.append("\(place): no button to press"); return }
            let point = spot ?? CGPoint(x: button.frame.midX, y: button.frame.midY)
            spot = point
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y)).tap()
            let out = poll(10, every: 0.1) { isOut(panel) }
            record(app, "Right toolbar - \(place)", fullScreen: true)
            guard out else { missing.append("\(place): \(panel.exists ? "\(panel.frame)" : "no panel")"); return }
            app.buttons["chat-tools-close"].firstMatch.tap()
            if !panel.gone(within: 10) { missing.append("\(place): does not close") }
        }
        waitForChat("herdr-app", in: app)
        press("long chat")
        selectAgent("llm-opt", in: app)
        waitForChat("llm-opt", in: app)
        press("second chat")
        selectAgent("herdr-app", in: app)
        waitForChat("herdr-app", in: app)
        press("back in the long chat")
        XCTAssertEqual(missing, [])
    }

    /// A finger rarely meets the middle of the button, stays a moment and slips a little: the
    /// whole button answers all of it, and right after an agent was picked too.
    func testRightToolbarButtonAnswersAFingerAnywhereOnIt() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("iPad layouts") }
        XCUIDevice.shared.orientation = .portrait
        let app = launch(environment: ["HERDR_NO_ANIMATIONS": "0", "HERDR_CHAT_UX_TOOLS": "1"])
        let panel = element(app, "chat-tools-panel")
        let button = app.buttons["chat-tools-toggle"].firstMatch
        waitForChat("herdr-app", in: app)
        XCTAssertTrue(button.waitForHittable(timeout: 10), app.debugDescription)
        let frame = try XCTUnwrap(button.frameOnScreen, app.debugDescription)
        var unanswered: [String] = []
        let places: [(String, CGVector)] = [
            ("middle", CGVector(dx: 0.5, dy: 0.5)), ("left", CGVector(dx: 0.12, dy: 0.5)),
            ("right", CGVector(dx: 0.88, dy: 0.5)), ("top", CGVector(dx: 0.5, dy: 0.12)),
            ("bottom", CGVector(dx: 0.5, dy: 0.88)),
        ]
        for (place, offset) in places {
            let point = button.coordinate(withNormalizedOffset: offset)
            let presses: [(String, () -> Void)] = [
                ("tap", { point.tap() }),
                ("press of 0.3 s", { point.press(forDuration: 0.3) }),
                ("press that slips", {
                    point.press(forDuration: 0.1, thenDragTo: point.withOffset(CGVector(dx: 3, dy: 3)))
                }),
            ]
            for (kind, press) in presses {
                press()
                guard poll(3, every: 0.2, { isOut(panel) }) else { unanswered.append("\(place), \(kind)"); continue }
                app.buttons["chat-tools-close"].firstMatch.tap()
                XCTAssertTrue(panel.gone(within: 5), "\(place), \(kind): the panel closes")
            }
        }
        record(app, "Right toolbar button - after every press", fullScreen: true)
        XCTAssertEqual(unanswered, [])
        assertToolbarAnswersRightAfterPickingAnAgent(frame, in: app)
    }

    /// Upright, the agents float over the chat on a dim that takes the presses. Once an agent is
    /// picked the chat's buttons must answer at once, not when the dim's animation has run out.
    /// `frame` is the toolbar button's, read while one chat was open: with a second one kept open
    /// behind it, XCTest reports a wrong frame.
    private func assertToolbarAnswersRightAfterPickingAnAgent(_ frame: CGRect, in app: XCUIApplication) {
        let panel = element(app, "chat-tools-panel")
        let button = CGPoint(x: frame.midX, y: frame.midY)
        // Each chat is opened once first, so that the presses below meet a chat that is ready. At
        // rest a touch at that point must open its panel, or those presses say nothing.
        for name in ["llm-opt", "herdr-app"] {
            app.showSidebarIfHidden()
            selectAgent(name, in: app)
            waitForChat(name, in: app)
            XCTAssertTrue(touchAtOnce(button), "XCTest did not send the touch")
            XCTAssertTrue(poll(3, every: 0.2) { isOut(panel) }, "\(name): \(frame) is not the button")
            app.buttons["chat-tools-close"].firstMatch.tap()
            XCTAssertTrue(panel.gone(within: 5), "\(name): the panel closes")
        }
        // The dim took every press in the first 0.65 seconds. On a slow simulator a press can come
        // later than that, which says nothing: at least one of each agent's must be in time.
        var lost: [String] = [], inTime = Set<String>()
        for (name, wait) in [("llm-opt", 0.3), ("herdr-app", 0.4), ("llm-opt", 0.5), ("herdr-app", 0.3)] {
            app.showSidebarIfHidden()
            let row = app.staticTexts[name].firstMatch
            XCTAssertTrue(row.waitForHittable(timeout: 10), app.debugDescription)
            Thread.sleep(forTimeInterval: 0.6) // the list has slid in
            let agent = CGPoint(x: row.frame.midX, y: row.frame.midY)
            let picked = Date()
            XCTAssertTrue(touchAtOnce(agent))
            Thread.sleep(until: picked.addingTimeInterval(wait))
            XCTAssertTrue(touchAtOnce(button))
            if Date().timeIntervalSince(picked) < 0.65 { inTime.insert(name) }
            guard poll(3, every: 0.2, { isOut(panel) }) else { lost.append("\(name) after \(wait) s"); continue }
            app.buttons["chat-tools-close"].firstMatch.tap()
            XCTAssertTrue(panel.gone(within: 5), "\(name): the panel closes")
        }
        XCTAssertEqual(lost, [], "presses lost right after picking an agent")
        XCTAssertEqual(inTime.count, 2, "too late to tell: only \(inTime) was pressed within 0.65 s")
    }

    func testRightToolbarKeepsTabAndTerminalPerAgentAcrossSwitch() {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if wide {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: ["HERDR_CHAT_UX_TOOLS": "1", "HERDR_CHAT_UX_STATIC": "1"])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12), app.debugDescription)

        let panel = element(app, "chat-tools-panel")
        let terminalTab = app.buttons["side-panel-tab-tool:terminal"].firstMatch
        let copy = app.buttons["chat-tool-terminal-copy-pane-id"]
        let create = app.buttons["chat-tool-terminal-new"]

        tapFrontToolsToggle(in: app)
        openSidePanelTool("terminal", in: app)
        XCTAssertTrue(create.exists(within: 5), app.debugDescription)
        let agentCopyLabel = copy.label
        create.tap()
        XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label != agentCopyLabel }, app.debugDescription)
        let shellCopyLabel = copy.label

        if wide {
            // Switching Chat -> Terminal -> Chat must not forget the open side panel.
            app.buttons["chat-switch-terminal"].tap()
            XCTAssertTrue(panel.gone(within: 5))
            app.buttons["chat-switch-chat"].tap()
            XCTAssertTrue(panel.exists(within: 5), "Returning from Terminal mode must restore the side panel")
            XCTAssertTrue(terminalTab.exists(within: 5) && terminalTab.isSelected)
            XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label == shellCopyLabel },
                          "Expected shell \(shellCopyLabel), got \(copy.label)")
        }

        // Dismiss the phone sheet before using the underlying navigation bar.
        if !wide {
            app.buttons["chat-tools-close"].firstMatch.tap()
            XCTAssertTrue(panel.gone(within: 5))
        }
        // Switch to Agent B: B has its own closed state.
        selectAgent("llm-opt", in: app)
        XCTAssertTrue(element(app, "chat-view").exists(within: 10), app.debugDescription)
        XCTAssertTrue(panel.gone(within: 5), "Agent B must stay closed")

        // Switch back to Agent A.
        selectAgent("herdr-app", in: app)
        XCTAssertTrue(element(app, "chat-view").exists(within: 10), app.debugDescription)
        if wide {
            XCTAssertTrue(panel.exists(within: 5), "Agent A must reopen its side panel")
            XCTAssertTrue(terminalTab.exists(within: 5) && terminalTab.isSelected)
            XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label == shellCopyLabel },
                          "Agent A must keep selected shell \(shellCopyLabel), got \(copy.label)")
            // Only explicit user close forgets it.
            app.buttons["chat-tools-close"].tap()
            XCTAssertTrue(panel.gone(within: 5))
            selectAgent("llm-opt", in: app)
            XCTAssertTrue(element(app, "chat-view").exists(within: 10), app.debugDescription)
            selectAgent("herdr-app", in: app)
            XCTAssertTrue(element(app, "chat-view").exists(within: 10), app.debugDescription)
            XCTAssertTrue(panel.gone(within: 5), "Explicitly closed panel must stay closed on return")
        } else {
            // Phone width: never open a covering panel on return, but remember the terminal for when opened.
            XCTAssertTrue(panel.gone(within: 5), "Phone width must not restore a covering tools panel")
            tapFrontToolsToggle(in: app)
            XCTAssertTrue(panel.exists(within: 5), app.debugDescription)
            XCTAssertTrue(terminalTab.exists(within: 5) && terminalTab.isSelected)
            XCTAssertTrue(poll(5, every: 0.1) { copy.exists && copy.label == shellCopyLabel },
                          "Reopening on phone width must keep selected shell \(shellCopyLabel), got \(copy.label)")
        }
    }

    func testChatToolsFloatingPanelAndInlineMedia() {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if wide {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: ["HERDR_CHAT_UX_TOOLS": "1", "HERDR_CHAT_UX_STATIC": "1"])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12))
        app.buttons["chat-tools-toggle"].tap()

        let panel = element(app, "chat-tools-panel")
        XCTAssertTrue(panel.exists(within: 5), app.debugDescription)

        // Start page opens with "Made in this chat" and opens Terminal, Your messages, and Files as tabs.
        let toolTitle = app.staticTexts["chat-tools-title"].firstMatch
        XCTAssertTrue(toolTitle.exists(within: 5), app.debugDescription)
        XCTAssertEqual(toolTitle.label, "Made in this chat")
        for id in ["terminal", "prompts", "files"] {
            openSidePanelTool(id, in: app)
            let tab = app.buttons["side-panel-tab-tool:" + id].firstMatch
            XCTAssertTrue(tab.exists(within: 5), "Missing side panel tab \(id)")
            XCTAssertTrue(tab.isSelected)
        }

        if wide {
            // Floating panel starts near the top under the status bar (not ~185 pt down).
            XCTAssertLessThan(panel.frame.minY, 80,
                              "Docked tools panel should start near the top safe area, got minY=\(panel.frame.minY)")
            // Page header buttons stay inside the chat column and never overlap the panel.
            for id in ["terminal-find", "terminal-refresh"] {
                let button = app.buttons[id].firstMatch
                if button.exists {
                    XCTAssertLessThanOrEqual(button.frame.maxX, panel.frame.minX + 1,
                                             "Header button \(id) overlaps tools panel")
                }
            }
        }

        let audio = app.buttons["Audio/Sample.mp3"].firstMatch
        XCTAssertTrue(audio.exists(within: 8), app.debugDescription)
        audio.tap()

        // Docked beside the chat (iPad landscape) or in the sheet (iPhone, narrow iPad
        // windows), media plays in its file tab; it never jumps to a full-screen viewer.
        do {
            let player = element(app, "preview-media-player")
            XCTAssertTrue(player.exists(within: 8), app.debugDescription)
            XCTAssertTrue(app.buttons["preview-media-play-pause"].firstMatch.exists(within: 5))
            XCTAssertTrue(app.buttons["preview-media-fullscreen"].firstMatch.exists(within: 5))
            let mediaTab = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "side-panel-tab-file:")).firstMatch
            XCTAssertTrue(mediaTab.exists(within: 5) && mediaTab.isSelected)
            record(app, wide ? "Chat tools - floating panel inline media" : "Chat tools - covering panel inline media",
                   fullScreen: true)

            // Opened by a tap, it plays once. Paused, it stays paused when the tab is
            // switched away and back: before the fix a tab switch made a new player that started again.
            let playPause = app.buttons["preview-media-play-pause"].firstMatch
            XCTAssertTrue(poll(5, every: 0.1) { playPause.label == "Pause" }, "Inline media should start once when opened")
            playPause.tap()
            XCTAssertTrue(poll(3, every: 0.1) { playPause.label == "Play" }, "Pause did not take")
            openSidePanelTool("files", in: app)
            mediaTab.tap()
            XCTAssertTrue(playPause.exists(within: 5), app.debugDescription)
            XCTAssertFalse(poll(2, every: 0.1) { playPause.label == "Pause" },
                           "Paused media started playing again after switching tabs")
        }

        // Landscape docks the panel on both devices. Full size covers the chat and its header.
        openSidePanelTool("files", in: app)
        if !wide {
            rotated = true
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        let device = wide ? "iPad" : "iPhone"
        let chat = element(app, "chat-view")
        let divider = element(app, "chat-tools-resize")
        let refresh = app.buttons["terminal-refresh"].firstMatch
        let sizeToggle = app.buttons["side-panel-fullsize"].firstMatch
        let file = app.buttons["Reports/Release.md"].firstMatch
        XCTAssertTrue(divider.exists(within: 10), "landscape docks the panel: \(app.debugDescription)")
        XCTAssertTrue(file.exists(within: 8), app.debugDescription)
        XCTAssertTrue(refresh.exists(within: 5), app.debugDescription)
        XCTAssertEqual(sizeToggle.label, "Full size")
        panel.waitForSettledFrame()
        let docked = panel.frame
        XCTAssertLessThanOrEqual(chat.frame.maxX, docked.minX + 1, "the docked panel must sit beside the chat")
        record(app, "Chat tools - \(device) landscape docked panel", fullScreen: true)

        sizeToggle.tap()
        XCTAssertTrue(divider.gone(within: 5), "the full-size panel has no divider: \(app.debugDescription)")
        XCTAssertTrue(refresh.gone(within: 5), "the full-size panel covers the chat header: \(app.debugDescription)")
        XCTAssertTrue(poll(5, every: 0.1) { sizeToggle.label == "Exit full size" }, app.debugDescription)
        panel.waitForSettledFrame()
        // The chat beside the docked panel is at least 280 pt wide, and full size takes that width.
        XCTAssertGreaterThan(panel.frame.width, docked.width + 200, "the panel did not take the chat's width")
        XCTAssertTrue(file.exists(within: 5), "expanding lost the open tool: \(app.debugDescription)")
        record(app, "Chat tools - \(device) landscape full-size panel", fullScreen: true)

        sizeToggle.tap()
        XCTAssertTrue(divider.exists(within: 5), "the panel did not shrink: \(app.debugDescription)")
    }

    func testChatToolsLargeVideoShowsProgressThenPlays() {
        let wide = UIDevice.current.userInterfaceIdiom == .pad
        if wide {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: [
            "HERDR_CHAT_UX_TOOLS": "1",
            "HERDR_CHAT_UX_STATIC": "1",
            "HERDR_CHAT_UX_LARGE_MEDIA": "1",
        ])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12))
        app.buttons["chat-tools-toggle"].tap()
        openSidePanelTool("files", in: app)

        let video = app.buttons["Videos/Demo.mp4"].firstMatch
        XCTAssertTrue(video.exists(within: 8), app.debugDescription)
        video.tap()

        // Over the old 32 MiB cap (34 MiB): streams chunks with a progress bar, then plays.
        let progressBar = element(app, "chat-preview-download-progress")
        XCTAssertTrue(progressBar.exists(within: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["chat-preview-download-cancel"].firstMatch.exists(within: 2))

        let player = element(app, "preview-media-player")
        XCTAssertTrue(player.exists(within: 15), app.debugDescription)
        let playPause = app.buttons["preview-media-play-pause"].firstMatch
        XCTAssertTrue(playPause.exists(within: 5), app.debugDescription)
        XCTAssertTrue(poll(6, every: 0.1) { playPause.label == "Pause" },
                      "Large streamed video should start playing once downloaded")
    }

    /// A video this device cannot play says so and can be shared, instead of a player that
    /// stays at 0:00.
    func testChatToolsSaysAVideoCannotBePlayed() {
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            rotated = true
        }
        let app = launch(environment: [
            "HERDR_CHAT_UX_TOOLS": "1",
            "HERDR_CHAT_UX_STATIC": "1",
            "HERDR_CHAT_UX_WEBM": "1",
        ])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12))
        app.buttons["chat-tools-toggle"].tap()
        openSidePanelTool("files", in: app)

        let video = app.buttons["Videos/Demo.webm"].firstMatch
        XCTAssertTrue(video.exists(within: 8), app.debugDescription)
        video.tap()

        XCTAssertTrue(element(app, "preview-media-unplayable").exists(within: 10), app.debugDescription)
        XCTAssertFalse(app.buttons["preview-media-play-pause"].firstMatch.exists, "no player for a file that cannot play")
        XCTAssertTrue(app.buttons["preview-media-share"].firstMatch.isHittableOnScreen, app.debugDescription)
        record(app, "Chat tools - video that cannot be played", fullScreen: true)
    }

    func testChatToolsSlidePreservesTheSelectedTabAndDraft() {
        let app = launch(environment: ["HERDR_NO_ANIMATIONS": "0", "HERDR_CHAT_UX_TOOLS": "1", "HERDR_CHAT_UX_STATIC": "1"])
        let toggle = app.buttons["chat-tools-toggle"]
        let draft = app.textViews["terminal-reply-input"]
        let panel = element(app, "chat-tools-panel")
        XCTAssertTrue(draft.exists(within: 8))
        draft.tap()
        draft.typeText("Keep this draft")
        toggle.tap()
        XCTAssertTrue(panel.exists(within: 5))
        let panelFrame = panel.frame
        for name in ["terminal", "files", "prompts"] {
            openSidePanelTool(name, in: app)
            let tab = app.buttons["side-panel-tab-tool:" + name].firstMatch
            XCTAssertTrue(tab.isSelected)
            XCTAssertEqual(panel.frame.minX, panelFrame.minX, accuracy: 1)
            XCTAssertEqual(panel.frame.width, panelFrame.width, accuracy: 1)
        }
        let search = app.textFields["chat-tools-prompts-field"]
        XCTAssertTrue(search.exists(within: 5))
        search.tap()
        search.typeText("Check")
        app.buttons["chat-tools-close"].tap()
        XCTAssertTrue(poll(5, every: 0.1) { !panel.exists && draft.isHittableOnScreen })
        toggle.tap()
        XCTAssertTrue(search.exists(within: 5))
        XCTAssertEqual(search.value as? String, "Check")
        toggle.tap()
        XCTAssertTrue(poll(5, every: 0.1) { !panel.exists && draft.isHittableOnScreen })
        XCTAssertEqual(draft.value as? String, "Keep this draft")
    }

    /// Files and its focused search follow the panel between the phone sheet and dock.
    /// Expanding and shrinking the dock must also keep the same open tool (#1315).
    func testChatToolsKeepTheOpenToolWhenTurningThePhoneDocksThePanel() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone,
                          "turning the phone moves the panel between covering and docked")
        XCUIDevice.shared.orientation = .portrait
        let app = launch(environment: ["HERDR_CHAT_UX_TOOLS": "1", "HERDR_CHAT_UX_STATIC": "1"])
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12), app.debugDescription)
        app.buttons["chat-tools-toggle"].tap()
        openSidePanelTool("files", in: app)
        let search = app.textFields["chat-tools-files-field"].firstMatch
        XCTAssertTrue(search.exists(within: 5), app.debugDescription)
        search.tap()
        search.typeText("notes")
        let focused = {
            search.exists && search.value as? String == "notes" &&
                search.value(forKey: "hasKeyboardFocus") as? Bool == true
        }
        XCTAssertTrue(focused(), app.debugDescription)
        let divider = element(app, "chat-tools-resize")
        XCTAssertFalse(divider.exists, "the portrait phone's panel covers the chat")

        rotated = true
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(divider.exists(within: 10), "landscape docks the panel: \(app.debugDescription)")
        XCTAssertTrue(poll(5, every: 0.1, focused), "docking lost Files search focus or its query")

        let refresh = app.buttons["terminal-refresh"].firstMatch
        XCTAssertTrue(refresh.exists(within: 5), app.debugDescription)
        let expand = app.buttons["side-panel-fullsize"].firstMatch
        expand.waitForSettledFrame()
        expand.tap()
        XCTAssertTrue(divider.gone(within: 5))
        XCTAssertTrue(refresh.gone(within: 5), "the chat header covers the full-size tools: \(app.debugDescription)")
        XCTAssertTrue(focused(), "expanding rebuilt the open tool")
        XCTAssertTrue(expand.isHittableOnScreen, app.debugDescription)
        expand.tap()
        XCTAssertTrue(divider.exists(within: 5), "the panel did not shrink: \(app.debugDescription)")
        XCTAssertTrue(refresh.exists(within: 5), app.debugDescription)
        XCTAssertTrue(focused(), "shrinking rebuilt the open tool")

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(divider.gone(within: 10), "portrait covers the chat again: \(app.debugDescription)")
        XCTAssertTrue(poll(5, every: 0.1, focused), "returning to the sheet lost Files search focus or its query")
        // Search regains focus before the rotation finishes. A tap during the slide hit List instead of Close.
        let close = app.buttons["chat-tools-close"].firstMatch
        close.waitForSettledFrame()
        close.tap()
        XCTAssertTrue(element(app, "chat-tools-panel").gone(within: 5))
    }

    func testChatToolsSearchFindsAnOlderPromptWithoutManualPaging() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12))
        app.buttons["chat-tools-toggle"].tap()
        openSidePanelTool("prompts", in: app)
        let search = app.textFields["chat-tools-prompts-field"]
        XCTAssertTrue(search.exists(within: 5))
        search.tap()
        search.typeText("Synthetic question 1:")
        let add = app.buttons.matching(NSPredicate(format: "label == %@", "Add to draft")).firstMatch
        XCTAssertTrue(add.exists(within: 10), app.debugDescription)
        add.tap()
        let close = app.buttons["chat-tools-close"]
        if close.exists { close.tap() }
        XCTAssertEqual(app.textViews["terminal-reply-input"].value as? String, "Synthetic question 1: is check 1 green?")
    }

    func testLiveDictationKeepsDraftSeparateAndAcceptsWithoutUploading() {
        let words = "Check the latest build and read the release notes press enter"
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1", "HERDR_DICTATION_TIMEOUT": "1",
                                       "HERDR_DICTATION_PREVIEW": words])
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 10))
        field.tap()
        field.typeText("Draft")
        let mic = app.buttons.matching(identifier: "composer-dictation").firstMatch
        mic.tap()
        let caption = app.staticTexts["dictation-live-preview"].firstMatch
        XCTAssertTrue(caption.exists(within: 5))
        XCTAssertEqual(caption.label, words)
        XCTAssertEqual(field.value as? String, "Draft")
        record(app, "Dictation - live preview", fullScreen: true)
        app.buttons["dictation-use-now"].firstMatch.tap()
        // The fixture fails every initial upload. Only the local action can produce this draft.
        let draft = "Draft " + words
        XCTAssertTrue(poll(5, every: 0.1) { field.value as? String == draft && field.isEnabled })
        XCTAssertFalse(caption.exists)
        XCTAssertFalse(app.alerts["Dictation"].exists)
        record(app, "Dictation - use now", fullScreen: true)

        // The usual Stop still asks for cleanup. Neither a timeout nor a paid retry should
        // insert the speculative words a second time.
        mic.tap()
        XCTAssertTrue(caption.exists(within: 5))
        let stop = app.buttons["Stop dictation"].firstMatch
        guard stop.exists(within: 5) else { return XCTFail(app.debugDescription) }
        stop.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let alert = app.alerts["Dictation"]
        XCTAssertTrue(alert.buttons["Use live text"].exists(within: 5))
        alert.buttons["Retry"].tap()
        XCTAssertTrue(poll(5, every: 0.1) {
            field.value as? String == draft + " Recovered words press enter"
        })
    }

    func testDictationTimeoutCanRetryTheSameAudioWithoutSending() {
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1", "HERDR_DICTATION_TIMEOUT": "1"])
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 10))
        field.tap()
        field.typeText("Draft")
        // The system keyboard also has a “Dictate” button. Keep it up while tapping ours.
        let mic = app.buttons.matching(identifier: "composer-dictation").firstMatch
        XCTAssertTrue(mic.isHittableOnScreen)
        XCTAssertEqual(mic.label, "Dictate")
        mic.tap()
        // Recording dismisses the keyboard and moves the control. Resolve the visible Stop
        // button after the layout change instead of reusing the idle accessibility snapshot.
        let stop = app.buttons["Stop dictation"].firstMatch
        guard stop.exists(within: 5) else { return XCTFail(app.debugDescription) }
        stop.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let alert = app.alerts["Dictation"]
        XCTAssertTrue(alert.buttons["Retry"].exists(within: 5))
        XCTAssertFalse(alert.buttons["Use live text"].exists)
        XCTAssertTrue(alert.buttons["Save audio"].exists)
        XCTAssertTrue(alert.buttons["Later"].exists)
        record(app, "Dictation - timeout", fullScreen: true)
        alert.buttons["Retry"].tap()
        XCTAssertTrue(poll(5, every: 0.1) { field.value as? String == "Draft Recovered words press enter" })
        record(app, "Dictation - recovered", fullScreen: true)
    }

    func testCappedDictationTimeoutWarnsBeforeUsingLiveText() {
        let words = "Check the latest build"
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1", "HERDR_DICTATION_TIMEOUT": "1",
                                       "HERDR_DICTATION_PREVIEW": words, "HERDR_DICTATION_LIMIT": words])
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 10))
        app.buttons.matching(identifier: "composer-dictation").firstMatch.tap()
        let alert = app.alerts["Dictation"]
        XCTAssertTrue(alert.buttons["Use live text"].exists(within: 10))
        let message = alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "timed out")).firstMatch
        XCTAssertTrue(message.label.contains("limit of 2 minutes"))
        XCTAssertTrue(message.label.contains("Recording kept"))
        XCTAssertTrue(alert.buttons["Retry"].exists)
        XCTAssertTrue(alert.buttons["Save audio"].exists)
        record(app, "Dictation - capped timeout", fullScreen: true)
        alert.buttons["Use live text"].tap()
        XCTAssertTrue(poll(5, every: 0.1) { field.value as? String == words })
    }

    /// A cloud recording that runs into the two-minute limit still types what it heard, and says
    /// that the rest is missing.
    func testDictationStoppedAtTheLimitKeepsTheTextAndSaysSo() {
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1",
                                       "HERDR_DICTATION_LIMIT": "Check the latest build"])
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 10))
        field.tap()
        field.typeText("Draft")
        app.buttons.matching(identifier: "composer-dictation").firstMatch.tap()
        let alert = app.alerts["Dictation"]
        XCTAssertTrue(alert.staticTexts["Recording stopped at the limit of 2 minutes."].exists(within: 15))
        XCTAssertFalse(alert.buttons["Retry"].exists, "the text arrived, so there is nothing to retry")
        record(app, "Dictation - two-minute limit", fullScreen: true)
        alert.buttons["OK"].tap()
        XCTAssertTrue(poll(5, every: 0.1) { field.value as? String == "Draft Check the latest build" })
    }

    /// The same limit in a dictation the voice shortcut started: its command still runs, and the
    /// island says that recording stopped, without an alert over the composer.
    func testVoiceShortcutDictationStoppedAtTheLimitStillSends() {
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1",
                                       "HERDR_DICTATION_LIMIT": "Check the latest build press enter"])
        XCTAssertTrue(app.textViews["terminal-reply-input"].exists(within: 10))
        app.typeKey(XCUIKeyboardKey.space.rawValue, modifierFlags: [.command, .shift])
        let notice = app.staticTexts["voice-command-notice"].firstMatch
        XCTAssertTrue(notice.exists(within: 15))
        XCTAssertEqual(notice.label, "Recording stopped at the limit of 2 minutes.")
        XCTAssertFalse(app.alerts["Dictation"].exists)
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Check the latest build"))
        XCTAssertTrue(sent.firstMatch.exists(within: 10), "\"press enter\" should still send the message")
        record(app, "Dictation - two-minute limit, voice shortcut", fullScreen: true)
    }

    func testGrowingDraftLeavesTheLastLineReachable() {
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1"])
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 12))
        field.tap()
        let original = field.frame.height
        field.typeText(String(repeating: "A few more words to wrap the current draft. ", count: 8))
        XCTAssertTrue(poll(5, every: 0.1) { field.frame.height > original })
        assertTailGap(app, "multiline draft")
    }

    func testChatSizeTablesMetadataAndRefresh() {
        let app = launch()
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        let model = app.staticTexts["chat-model"]
        XCTAssertTrue(model.exists(within: 12), app.debugDescription)
        XCTAssertTrue(model.label.contains("fixture-model"))
        XCTAssertEqual(model.label, "Model: omp, fixture, fixture-model, effort high",
                       "the model line names the harness and effort (omp · fixture-model · high)")
        openStatusBoard(in: app)
        XCTAssertTrue(app.staticTexts["Review the table"].exists)
        XCTAssertTrue(app.staticTexts["Ship after review"].exists(within: 5), app.debugDescription)
        // The pause icon marks a blocked item; the long "Blocked · <blocker>" line is gone.
        let blockedText = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "Blocked ·", "Independent review")
        XCTAssertEqual(app.descendants(matching: .any).matching(blockedText).count, 0, app.debugDescription)
        record(app, "Native current model, expanded TODO and fixture recap")
        app.buttons["chat-status-line"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-status-board"].firstMatch.gone(within: 5), "the board closes")

        app.buttons["terminal-actions"].tap()
        app.buttons["Reset"].tap()
        dismissTextSizeMenu(app)
        let initialHeight = model.frame.height
        for _ in 0..<4 {
            app.buttons["terminal-actions"].tap()
            app.menuEntry("terminal-font-increase", label: "Increase").tap()
            dismissTextSizeMenu(app)
        }
        XCTAssertGreaterThan(model.frame.height, initialHeight)
        record(app, "Chat-only larger text through existing size controls")

        app.buttons["terminal-refresh"].tap()
        XCTAssertTrue(app.staticTexts["Refreshing chat…"].exists(within: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Up to date"].exists(within: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Review the table"].exists)
        record(app, "Chat refresh result notice")
        XCTAssertTrue(app.staticTexts["Up to date"].gone(within: 8), "Up to date goes by itself")
        XCTAssertTrue(model.waitForHittable(timeout: 5), "the model label is on screen")
        assertTailGap(app, "Following the tail after a refresh")
        record(app, "Tail gap between the model label and the composer")
        record(app, "Manual chat refresh completes without clearing the conversation")

        app.buttons["terminal-actions"].tap()
        app.buttons["Reset"].tap()
        dismissTextSizeMenu(app)
        guard let table = app.descendants(matching: .any).matching(identifier: "chat-markdown-table").allElementsBoundByIndex.last else {
            return XCTFail("The fixture table must be rendered: \(app.debugDescription)")
        }
        for _ in 0..<4 where !table.isHittableOnScreen { chat.swipeDown() }
        XCTAssertTrue(table.isHittableOnScreen, app.debugDescription)
        XCTAssertLessThanOrEqual(table.frame.maxX, chat.frame.maxX + 1)
        XCTAssertGreaterThanOrEqual(table.frame.minX, chat.frame.minX - 1)
        let description = app.staticTexts["A deliberately long description that must wrap within its column"].firstMatch
        XCTAssertGreaterThan(description.frame.height, 30)
        record(app, "Three-column table wraps within the phone width")
    }

    private func openStatusBoard(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let statusLine = app.buttons["chat-status-line"]
        XCTAssertTrue(statusLine.waitForHittable(timeout: 12), "status line should be shown: \(app.debugDescription)", file: file, line: line)
        statusLine.tap()
    }

    func testToDoShowsTheCurrentTopicAndWhatIsLeftOfTheOthers() {
        let app = launch(plan: "six")
        openStatusBoard(in: app)
        let topics = app.buttons.matching(identifier: "chat-plan-topic")
        let build = topics.element(boundBy: 0), ship = topics.element(boundBy: 1)
        XCTAssertTrue(build.exists(within: 12), app.debugDescription)
        XCTAssertEqual([build.label, ship.label], ["Build, 2 of 4 left", "Ship, 2 of 2 left"])
        let rows = ["one", "two", "three", "four", "five", "six"].map { app.staticTexts["Plan item \($0)"] }
        XCTAssertEqual(rows.map(\.exists), [false, false, true, true, false, false],
                       "only what is left of the topic the agent works on: \(app.debugDescription)")
        record(app, "To-do: the current topic open, the other in one line")

        let done = app.buttons["chat-plan-more"]
        XCTAssertEqual(done.label, "2 done")
        done.tap()
        XCTAssertTrue(rows[0].exists(within: 5), app.debugDescription)
        ship.tap()
        XCTAssertTrue(rows[5].exists(within: 5), app.debugDescription)
        XCTAssertEqual(rows.map(\.exists), Array(repeating: true, count: 6))
        record(app, "To-do: everything opened")

        build.tap()
        // The status line keeps naming item three, the one in progress.
        XCTAssertTrue(rows[3].gone(within: 5), app.debugDescription)
        XCTAssertTrue(rows[5].exists, "the topic the reader opened stays open")
    }

    /// Round 3 item 1: omp's `task` subagents show under the plan like the terminal's
    /// Subagents box: running ones as rows, finished ones folded; a row opens that
    /// subagent's own conversation, read-only.
    func testSubagentsCardShowsRunningRowsAndOpensASubagentTranscript() {
        let app = launch(subagents: true)
        openStatusBoard(in: app)
        let toggle = app.buttons["chat-subagents-toggle"]
        XCTAssertTrue(toggle.exists(within: 12), app.debugDescription)
        XCTAssertEqual(toggle.label, "Helpers, 2 running")
        let rows = app.descendants(matching: .any).matching(identifier: "chat-subagent-row")
        XCTAssertEqual(rows.count, 2, "finished subagents start folded: \(app.debugDescription)")
        XCTAssertTrue(rows.element(boundBy: 0).label.hasPrefix("DaemonHeadReview, Review the daemon head, running"),
                      rows.element(boundBy: 0).label)
        XCTAssertTrue(rows.element(boundBy: 1).label.hasPrefix("AppHeadReview, Review the app head, running"),
                      rows.element(boundBy: 1).label)
        let finished = app.buttons["chat-subagents-finished"]
        XCTAssertTrue(finished.exists, app.debugDescription)
        XCTAssertEqual(finished.label, "1 finished")
        record(app, "Subagents card: two running, one finished folded")

        finished.tap()
        expectation(for: NSPredicate(format: "count == 3"), evaluatedWith: rows)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(rows.element(boundBy: 2).label, "MermaidRender, Render the diagram, completed, 5 min")
        finished.tap()
        expectation(for: NSPredicate(format: "count == 2"), evaluatedWith: rows)
        waitForExpectations(timeout: 5)

        toggle.tap()
        expectation(for: NSPredicate(format: "count == 0"), evaluatedWith: rows)
        waitForExpectations(timeout: 5)
        toggle.tap()
        expectation(for: NSPredicate(format: "count == 2"), evaluatedWith: rows)
        waitForExpectations(timeout: 5)

        rows.element(boundBy: 1).tap()
        let conversation = app.staticTexts["AppHeadReview fixture conversation."]
        XCTAssertTrue(conversation.exists(within: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["chat-subagent-done"].exists)
        record(app, "A subagent's own conversation, read-only")
        app.buttons["chat-subagent-done"].tap()
        XCTAssertTrue(conversation.gone(within: 5), app.debugDescription)
        XCTAssertTrue(toggle.exists)
    }

    /// gitmoot reviews the agent requested show in their own card, like the Subagents card:
    /// the pending one as a row saying where it runs, the finished one folded with its
    /// verdict; an owner's row opens that review's conversation, read-only.
    func testGitmootReviewCardShowsWhereReviewsRunAndOpensAReviewTranscript() {
        let app = launch(reviews: true)
        openStatusBoard(in: app)
        let toggle = app.buttons["chat-gitmoot-reviews-toggle"]
        XCTAssertTrue(toggle.exists(within: 12), app.debugDescription)
        XCTAssertEqual(toggle.label, "Reviews, 1 running")
        XCTAssertTrue(app.descendants(matching: .any)["chat-gitmoot-reviews"].firstMatch.exists)
        let rows = app.descendants(matching: .any).matching(identifier: "chat-gitmoot-review-row")
        XCTAssertEqual(rows.count, 1, "finished reviews start folded: \(app.debugDescription)")
        XCTAssertTrue(rows.element(boundBy: 0).label.hasPrefix(
            "PR #697 · herdr, herdr-astra-review, remote sandbox, rust, running"), rows.element(boundBy: 0).label)
        let finished = app.buttons["chat-gitmoot-reviews-finished"]
        XCTAssertTrue(finished.exists, app.debugDescription)
        XCTAssertEqual(finished.label, "1 finished")

        finished.tap()
        expectation(for: NSPredicate(format: "count == 2"), evaluatedWith: rows)
        waitForExpectations(timeout: 5)
        XCTAssertEqual(rows.element(boundBy: 1).label,
                       "PR #1112 · herdrup, herdrup-kimi-review, this machine, fixture-host, approved")
        record(app, "chat-gitmoot-review")

        rows.element(boundBy: 0).tap()
        let conversation = app.staticTexts["Review #697 fixture conversation."]
        XCTAssertTrue(conversation.exists(within: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Review pull request #697 at its head."].exists, app.debugDescription)
        XCTAssertTrue(app.buttons["chat-gitmoot-review-done"].exists)
        record(app, "chat-gitmoot-review-sheet")
        app.buttons["chat-gitmoot-review-done"].tap()
        XCTAssertTrue(conversation.gone(within: 5), app.debugDescription)
        XCTAssertTrue(toggle.exists)
    }

    /// herdr can serve a finished review's last cached export while it refreshes the final
    /// one: the sheet keeps reading while open, so the verdict that comes later shows
    /// (herdrup-desktop #977 post-merge review; a single read left it unread).
    func testAFinishedReviewsSheetShowsAVerdictServedLater() {
        let app = launch(reviews: true, environment: ["HERDR_CHAT_UX_REVIEW_LATE_VERDICT": "1"])
        openStatusBoard(in: app)
        let finished = app.buttons["chat-gitmoot-reviews-finished"]
        XCTAssertTrue(finished.exists(within: 12), app.debugDescription)
        finished.tap()
        let rows = app.descendants(matching: .any).matching(identifier: "chat-gitmoot-review-row")
        expectation(for: NSPredicate(format: "count == 2"), evaluatedWith: rows)
        waitForExpectations(timeout: 5)
        rows.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts["Review #1112 fixture conversation."].exists(within: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Review #1112 final verdict."].exists(within: 20),
                      "the sheet read again and shows the final export: \(app.debugDescription)")
        app.buttons["chat-gitmoot-review-done"].tap()
    }

    func testFinishedToDoIsOneLine() {
        let app = launch(plan: "done")
        openStatusBoard(in: app)
        XCTAssertTrue(app.staticTexts["All 3 tasks done"].exists(within: 12), app.debugDescription)
        let rows = ["one", "two", "three"].map { app.staticTexts["Plan item \($0)"] }
        XCTAssertEqual(rows.map(\.exists), [false, false, false], "a finished to-do says so in one line")
        record(app, "Finished to-do is one line")

        app.buttons["chat-plan-more"].tap()
        XCTAssertTrue(rows[0].exists(within: 5), app.debugDescription)
        XCTAssertEqual(rows.map(\.exists), [true, true, true])
    }

    /// Waits until the renderer has settled `tag`'s first block (`chat-mermaid` or `chat-svg`):
    /// its placeholder gone, an image or the code fallback in its place. A fresh launch builds
    /// the renderer's page (the 3.6 MB mermaid bundle in a new WebContent process) before the
    /// first draw, and the renderer itself allows that page 30 s and the first draw 20 s
    /// (`MermaidRenderer.pageTimeout`, `firstRenderTimeout`). A fixed 30 s wait gave up while
    /// the placeholder was still spinning on loaded hosted simulators (run 41441790156 job
    /// 125265193229 at 32 s, run 41354286757 job 124990913337 at 31 s); 7 to 20 s is usual.
    /// A block whose render failed through no fault of the diagram's asks once more on a fresh
    /// page (`MermaidRenderer.attempts`, 2), so its outcome can take 2 × (30 + 20) s; plus 5 s.
    /// Identifier queries keep each poll cheap for the app.
    private func waitForDiagramToSettle(_ app: XCUIApplication, _ tag: String) {
        let block = app.descendants(matching: .any).matching(identifier: tag).firstMatch
        XCTAssertTrue(block.exists(within: 12), app.debugDescription)
        let placeholder = app.descendants(matching: .any).matching(identifier: "\(tag)-placeholder").firstMatch
        _ = placeholder.gone(within: 2 * (30 + 20) + 5)
    }

    /// Why `tag`'s block shows its code instead (the error caption's DEBUG value,
    /// `MermaidRenderer.failureNote`), or "" when it does not.
    private func renderFailure(_ app: XCUIApplication, _ tag: String) -> String {
        let error = app.staticTexts.matching(identifier: "\(tag)-error").firstMatch
        return error.exists ? "couldn't render: \(error.value as? String ?? "")" : ""
    }

    /// #523 item 1: a closed ```mermaid fence is drawn as a diagram (not its code), rasterised
    /// sharp for this screen; tapping it opens the zoomable viewer, "Show code" swaps in the
    /// source, search still finds words that are only in the diagram source, and after a
    /// relaunch the diagram comes back from the disk cache at the same size.
    func testMermaidReplyRendersADiagramThatOpensTheViewer() {
        let app = launch(mermaid: true, environment: ["HERDR_CHAT_UX_STATIC": "1"])
        waitForDiagramToSettle(app, "chat-mermaid")
        let image = app.buttons["chat-mermaid-image"].firstMatch
        XCTAssertTrue(image.exists(within: 5),
                      "The diagram must finish rendering offscreen \(renderFailure(app, "chat-mermaid")): \(app.debugDescription)")
        XCTAssertFalse(app.staticTexts["chat-mermaid-error"].exists, "The fixture diagram is valid mermaid")
        XCTAssertGreaterThan(image.frame.width, 40, "\(image.frame)")
        XCTAssertGreaterThan(image.frame.height, 40, "\(image.frame)")
        XCTAssertTrue(image.label.hasPrefix("Mermaid diagram, graph TD"), image.label)
        // The image's DEBUG value: "drawn|blank <raster scale>x fresh|disk".
        let screenScale = Self.screenScale(app)
        let drawn = "drawn \(screenScale)x "
        XCTAssertTrue((image.value as? String ?? "").hasPrefix(drawn),
                      "The raster must hold a drawing at the screen's scale (\(drawn)): \(String(describing: image.value))")
        let shownSize = image.frame.size
        let code = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "D[Render offscreen]")).firstMatch
        XCTAssertFalse(code.exists, "The diagram source must not be drawn as code")
        record(app, "Mermaid reply drawn as a diagram")

        image.tap()
        let viewer = app.descendants(matching: .any)["chat-mermaid-viewer"].firstMatch
        XCTAssertTrue(viewer.exists(within: 10), app.debugDescription)
        XCTAssertGreaterThan(viewer.frame.height, 100, "\(viewer.frame)")
        record(app, "Mermaid viewer full screen")
        app.buttons["chat-mermaid-viewer-done"].tap()
        XCTAssertTrue(viewer.gone(within: 10))

        // The chat follows its tail, so the block's header can sit under the pane's floating
        // header, where a tap lands on Refresh: bring it into view the way a reader would.
        let toggle = app.buttons["chat-mermaid-toggle"]
        bringIntoView(toggle, in: app, "the diagram's code toggle")
        XCTAssertTrue(toggle.isHittableOnScreen, "\(toggle.frame)")
        toggle.tap()
        XCTAssertTrue(code.exists(within: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["chat-mermaid-image"].exists)
        toggle.tap()
        XCTAssertTrue(app.buttons["chat-mermaid-image"].exists(within: 5))

        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("Render offscreen")
        expectation(for: NSPredicate(format: "label == %@", "1/1"), evaluatedWith: app.staticTexts["terminal-find-count"])
        waitForExpectations(timeout: 5)

        // A relaunch draws nothing: the diagram comes back from the disk cache, at the size
        // it was shown at and still at the screen's scale.
        app.terminate()
        let relaunched = launch(mermaid: true, environment: ["HERDR_CHAT_UX_STATIC": "1"])
        let cachedImage = relaunched.buttons["chat-mermaid-image"].firstMatch
        XCTAssertTrue(cachedImage.exists(within: 30), relaunched.debugDescription)
        XCTAssertEqual(cachedImage.value as? String, drawn + "disk")
        XCTAssertEqual(cachedImage.frame.width, shownSize.width, accuracy: 0.5)
        XCTAssertEqual(cachedImage.frame.height, shownSize.height, accuracy: 0.5)
        record(relaunched, "Mermaid diagram from the disk cache after relaunch")
    }

    /// The owner's ```svg block (round 4) is drawn as an image in the app's colours, opens full
    /// screen, and shows its code on request; a broken SVG stays a code block.
    func testSVGReplyRendersAnImageAndABrokenOneStaysCode() {
        // Presentation only, so the fixture is held (`HERDR_CHAT_UX_STATIC`, as the Mermaid
        // test). Its second transcript poll lands about 33 s after the chat opens and appends
        // two replies; the chat follows its tail, so the reply moves up under a tap already
        // aimed. On run 42755948429 (job 129630244571) it landed 0.2 s before the "Show code"
        // tap: the tap hit the image, the viewer opened, and the source never showed. The
        // viewer's web view exposes the SVG's own text ("Clinic system (cloud)" in that run's
        // hierarchy), so the same misdirected tap can also pass the source wait and fail the
        // image check after it instead (bare "XCTAssertFalse failed", iPad run 41354286757).
        let app = launch(svg: true, environment: ["HERDR_CHAT_UX_STATIC": "1"])
        waitForDiagramToSettle(app, "chat-svg")
        let image = app.buttons["chat-svg-image"].firstMatch
        XCTAssertTrue(image.exists(within: 5),
                      "The SVG must finish rendering offscreen \(renderFailure(app, "chat-svg")): \(app.debugDescription)")
        XCTAssertGreaterThan(image.frame.width, 100, "\(image.frame)")
        // 900 × 360 drawn to the column: the aspect is the SVG's own.
        XCTAssertEqual(image.frame.width / image.frame.height, 2.5, accuracy: 0.05, "\(image.frame)")
        XCTAssertTrue((image.value as? String ?? "").hasPrefix("drawn "), String(describing: image.value))
        XCTAssertEqual(app.buttons.matching(identifier: "chat-svg-image").count, 1,
                       "Only the well-formed SVG is drawn")
        let source = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Clinic system (cloud)")).firstMatch
        XCTAssertFalse(source.exists, "The SVG's source must not be drawn as code")

        let broken = app.staticTexts["chat-svg-error"]
        XCTAssertTrue(broken.exists(within: 10), app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "<rect width=\"4\">")).firstMatch.exists,
                      "A malformed SVG falls back to its code")

        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        for _ in 0..<4 where !image.isHittableOnScreen {
            chat.swipeDown(velocity: .slow)
        }
        record(app, "SVG reply drawn as an image")
        image.tap()
        let viewer = app.descendants(matching: .any)["chat-svg-viewer"].firstMatch
        XCTAssertTrue(viewer.exists(within: 10), app.debugDescription)
        record(app, "SVG viewer full screen")
        app.buttons["chat-svg-viewer-done"].tap()
        XCTAssertTrue(viewer.gone(within: 10))

        let toggle = app.buttons["chat-svg-toggle"].firstMatch
        for _ in 0..<4 where !toggle.isHittableOnScreen {
            chat.swipeDown(velocity: .slow)
        }
        toggle.tap()
        XCTAssertTrue(source.exists(within: 5), "Show code reveals the SVG's source")
        XCTAssertFalse(app.buttons["chat-svg-image"].exists)
    }

    /// A drawn image refits when the chat narrows (owner, 2026-11-11: on iPhone Duo the whole
    /// transcript sat shifted left, every line cut off). Fitted to the landscape column, the
    /// image used to hold its block at that width after the turn back to portrait, so the
    /// block never saw the narrower width and never refitted; the too-wide row widened the
    /// transcript's stack, which the column centres, so every row started off the left edge.
    func testDrawnImageRefitsWhenTheChatNarrows() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone,
                          "turning the phone narrows the chat; the iPad column is the reader's width")
        XCUIDevice.shared.orientation = .portrait
        let app = launch(svg: true, environment: ["HERDR_CHAT_UX_STATIC": "1"])
        waitForDiagramToSettle(app, "chat-svg")
        let image = app.buttons["chat-svg-image"].firstMatch
        XCTAssertTrue(image.exists(within: 5),
                      "The SVG must finish rendering offscreen \(renderFailure(app, "chat-svg")): \(app.debugDescription)")
        let chat = element(app, "chat-view")
        let narrow = image.frame.width
        XCTAssertLessThanOrEqual(image.frame.maxX, chat.frame.maxX, "portrait: \(image.frame) in \(chat.frame)")

        rotated = true
        XCUIDevice.shared.orientation = .landscapeLeft
        // The landscape column is wider: the image is drawn again to fit it.
        let wide = settle(within: 60, { image.frame.width }, until: { $0 > narrow + 40 })
        XCTAssertGreaterThan(wide, narrow + 40, "landscape draws the image wider: \(image.frame)")
        record(app, "Image fitted to the landscape column")

        XCUIDevice.shared.orientation = .portrait
        let refit = settle(within: 30, { image.frame.width }, until: { abs($0 - narrow) < 1 })
        record(app, "Back in portrait")
        XCTAssertEqual(refit, narrow, accuracy: 1, "the image refits to the portrait column: \(image.frame)")
        XCTAssertGreaterThanOrEqual(image.frame.minX, chat.frame.minX, "image \(image.frame) in \(chat.frame)")
        XCTAssertLessThanOrEqual(image.frame.maxX, chat.frame.maxX, "image \(image.frame) in \(chat.frame)")
        let reply = app.staticTexts["The discovery board:"].firstMatch
        XCTAssertTrue(reply.exists, app.debugDescription)
        XCTAssertGreaterThanOrEqual(reply.frame.minX, chat.frame.minX,
                                    "the reply's text starts on screen: \(reply.frame) in \(chat.frame)")
    }

    /// An expanded thought reads as an aside (round 4): its text, list items and inline code in
    /// the secondary ink, a step smaller than the reply. Measured on the screen's pixels: the
    /// brightest pixel of a thought line is the secondary ink, a reply line's is the primary.
    func testExpandedThoughtIsDimmerAndSmallerThanTheReply() {
        // Presentation only, so the fixture is held (`HERDR_CHAT_UX_STATIC`): its second
        // transcript poll lands about 33 s after the chat opens and appends two replies, and
        // while the chat follows its tail that moves every line up between a frame read and
        // the screenshot (iPad run 41642629325 job 126092602640: chat open at 17.6 s, the
        // line read as bare background, 0.068, at 50.6 s).
        let app = launch(environment: ["HERDR_CHAT_UX_STATIC": "1", "HERDR_MOCK_CHAT_SHOW_DETAILS": "1"])
        let header = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                      "chat-thought", "Check the table")).firstMatch
        XCTAssertTrue(header.exists(within: 10), app.debugDescription)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        // The reply line, measured while the chat sits at its tail (it is on screen there),
        // before the thought opens above it and pushes it down under the composer.
        let reply = app.staticTexts["A complete fixture response."].firstMatch
        XCTAssertTrue(reply.exists(within: 5), app.debugDescription)
        for _ in 0..<4 where !reply.isHittableOnScreen {
            chat.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(reply.isHittableOnScreen, "\(reply.frame)")
        let replyInk = Self.brightest(reply.frame, in: XCUIScreen.main.screenshot().image, app: app)
        let replyHeight = reply.frame.height
        XCTAssertGreaterThan(replyInk, 0.85, "A reply line is drawn in the primary ink")

        for _ in 0..<4 where !header.isHittableOnScreen {
            chat.swipeDown(velocity: .slow)
        }
        header.tap()
        let open = app.descendants(matching: .any)["chat-thought-open"].firstMatch
        XCTAssertTrue(open.exists(within: 5), app.debugDescription)

        let lead = app.staticTexts["Check the table"].firstMatch
        let paragraph = app.staticTexts["Use wrapped cells and literal code."].firstMatch
        let item = app.staticTexts["Preserve Unicode: café"].firstMatch
        let code = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Find literal")).firstMatch
        for element in [lead, paragraph, item, code] {
            XCTAssertTrue(element.exists(within: 5), app.debugDescription)
        }
        // The chat's top edge fades content out under the bar (26 pt), the composer card
        // covers its bottom, and the jump-to-latest button floats just above the composer.
        // The top is the chat's own, or the Chat/Terminal switch's bottom if lower; the bottom
        // is the composer card's top, or the top of a floating button while it shows: the
        // jump button (its white arrow over a line read as 0.948 white on CI, #631 run
        // 42035642472) and the up arrow (it sat over "Use wrapped cells and literal code."
        // when it was centred in the column, 0.948 on runs 42364233460 and 42369140769).
        let mode = app.buttons["Terminal"].firstMatch
        let top = max(chat.frame.minY, mode.exists ? mode.frame.maxY : 0)
        let composer = app.descendants(matching: .any)["composer-card"].firstMatch
        let floating = [app.buttons["chat-jump-latest"].firstMatch, app.buttons["chat-jump-previous-mine"].firstMatch]
        func bottom() -> CGFloat {
            let card = composer.exists ? composer.frame.minY : chat.frame.maxY
            return floating.filter(\.exists).reduce(card) { min($0, $1.frame.minY - 8) }
        }
        record(app, "Expanded thought box")

        // Bring each line into the clear band on its own with one exact drag (no fling), then
        // measure it. The whole box (about 575 pt) does not always fit between the top fade and
        // the composer on an iPhone, so requiring all four lines on screen at once failed with
        // the last lines under the composer (y 771 and 788 on CI for #630 and an earlier run).
        // Each line is then read from a fresh screenshot and frame until the reading lands in
        // the secondary-ink band, for up to 5 s: one early screenshot could catch the box still
        // opening or the drag still settling and read the bare background (0.068 on CI for
        // #593, #594, #602, #613 and #614). A line that stays white, or stays too dim to read,
        // still fails with its last reading.
        for (name, element) in [("bold lead", lead), ("text", paragraph), ("list item", item), ("inline code", code)] {
            let target = (top + 40 + bottom()) / 2
            let offset = target - element.frame.midY
            if element.frame.minY < top + 40 || element.frame.maxY > bottom() {
                // A short touch, then a hold at the end: the drag moves the chat exactly
                // `offset` with no fling after it. A 0.2 s press first let the long-press menu
                // of the reply under the finger begin (run 42632930170 job 129213557250: the
                // reply drew lifted, the chat never moved, the lead stayed at y 135.3), and
                // letting go mid-drag flung the chat ~150 pt past the target (run 42364233460).
                let start = chat.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: offset)),
                            withVelocity: .default, thenHoldForDuration: 0.3)
            }
            XCTAssertTrue(poll(3, every: 0.2) {
                element.exists && element.frame.minY >= top + 40 && element.frame.maxY <= bottom() && element.isHittableOnScreen
            }, "The thought's \(name) must be on screen, clear of the top fade, the jump button and the composer: \(element.frame), clear band \(top + 40)…\(bottom())")
            var value = 0.0
            _ = poll(5, every: 0.25) {
                value = Self.brightest(element.frame, in: XCUIScreen.main.screenshot().image, app: app)
                return value > 0.5 && value < 0.75
            }
            XCTAssertLessThan(value, 0.75, "A thought's \(name) must be in the secondary ink, not white (\(value))")
            XCTAssertGreaterThan(value, 0.5, "A thought's \(name) must stay readable (\(value))")
        }
        XCTAssertLessThan(item.frame.height, replyHeight,
                          "A thought line is a type step smaller than a reply line")
    }

    /// The brightest pixel inside `frame` (points), as the mean of its RGB in 0…1.
    private static func brightest(_ frame: CGRect, in shot: UIImage, app: XCUIApplication) -> Double {
        guard let image = shot.cgImage else { return 0 }
        let scale = CGFloat(image.width) / max(app.frame.width, 1)
        let rect = CGRect(x: frame.minX * scale, y: frame.minY * scale,
                          width: frame.width * scale, height: frame.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return 0 }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drew = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return 0 }
        var best = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            best = max(best, Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2]))
        }
        return Double(best) / (3 * 255)
    }

    /// Pixels per point of this device's screen, from a screenshot of it.
    private static func screenScale(_ app: XCUIApplication) -> Int {
        let shot = XCUIScreen.main.screenshot().image
        let pixels = max(shot.size.width * shot.scale, shot.size.height * shot.scale)
        let points = max(app.frame.width, app.frame.height)
        return Int((pixels / max(points, 1)).rounded())
    }

    func testSearchRevealsThoughtAndKeepsActiveChat() {
        let app = launch()
        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5), app.debugDescription)
        field.tap()
        field.typeText(".*[x]")
        let result = app.staticTexts["chat-search-result"].firstMatch
        XCTAssertTrue(result.exists(within: 5), app.debugDescription)
        XCTAssertTrue(result.label.contains(".*[x]"))
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists)
        XCTAssertTrue(app.otherElements["chat-thought-open"].exists || app.descendants(matching: .any)["chat-thought-open"].exists)
        record(app, "Literal punctuation search reveals rendered thought without switching to Terminal")
        app.buttons["terminal-find"].tap()
        XCTAssertFalse(app.staticTexts["chat-search-result"].exists)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        chat.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["chat-jump-latest"].exists(within: 5), app.debugDescription)
        app.buttons["chat-jump-latest"].tap()
        XCTAssertTrue(app.staticTexts["chat-model"].exists(within: 5), app.debugDescription)
        record(app, "Tail position immediately after jumping")
        XCTAssertTrue(app.staticTexts["chat-model"].waitForHittable(timeout: 5), "the model label is on screen")
        XCTAssertFalse(app.buttons["chat-jump-latest"].exists, "The control must disappear at the measured tail")
        assertTailGap(app, "After the animated jump")
        record(app, "Centered clear-glass jump returns to latest without a composer fade")

        app.buttons["terminal-refresh"].tap()
        XCTAssertTrue(app.staticTexts["Refreshing chat…"].exists(within: 5))
        XCTAssertTrue(app.staticTexts["Up to date"].exists(within: 15))
        XCTAssertTrue(app.staticTexts["Incoming café update after refresh."].isHittableOnScreen)
        XCTAssertTrue(app.staticTexts["chat-model"].isHittableOnScreen, "New content must retain the tail while following")

        app.textViews["terminal-reply-input"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5))
        XCTAssertTrue(app.staticTexts["chat-model"].waitForHittable(timeout: 5), "the last line stays above the keyboard")
        record(app, "Following latest keeps the final line above the keyboard and composer")

        swipeChatDown(app)
        XCTAssertFalse(app.staticTexts["chat-model"].isHittableOnScreen, "The drag must move into history before refreshing")
        let incoming = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Incoming update ")).firstMatch
        let previousUpdate = incoming.label
        app.buttons["terminal-refresh"].tap()
        XCTAssertTrue(app.staticTexts["Refreshing chat…"].exists(within: 5))
        XCTAssertTrue(app.staticTexts["Up to date"].exists(within: 15))
        XCTAssertNotEqual(incoming.label, previousUpdate, "The refresh must deliver changed reply content before checking reader position")
        XCTAssertFalse(app.staticTexts["chat-model"].isHittableOnScreen, "An incoming reply must not pull the reader out of history")
        XCTAssertTrue(app.buttons["chat-jump-latest"].isHittableOnScreen)
        record(app, "Incoming content preserves manual history position")
    }

    func testUnicodeSearchNavigationSurvivesRefresh() {
        let app = launch()
        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("café")
        let count = app.staticTexts["terminal-find-count"]
        expectation(for: NSPredicate(format: "label == %@", "1/2"), evaluatedWith: count)
        waitForExpectations(timeout: 5)
        app.buttons["terminal-find-next"].tap()
        // On failure the element tree names what took the tap over the Next chevron.
        XCTAssertEqual(count.label, "2/2", app.debugDescription)
        app.buttons["terminal-find-next"].tap()
        XCTAssertEqual(count.label, "1/2")
        app.buttons["terminal-find-previous"].tap()
        XCTAssertEqual(count.label, "2/2")
        app.buttons["terminal-refresh"].tap()
        XCTAssertTrue(app.staticTexts["Up to date"].exists(within: 15), app.debugDescription)
        XCTAssertEqual(count.label, "2/3", "The new reply must add one match without moving the selected table match")
        app.buttons["terminal-refresh"].tap()
        XCTAssertTrue(app.staticTexts["Refreshing chat…"].exists(within: 5))
        XCTAssertTrue(app.staticTexts["Up to date"].exists(within: 15))
        XCTAssertEqual(count.label, "2/3", "A no-change refresh must not duplicate the incoming reply")
        record(app, "Unicode search counts an incoming reply and preserves selection through a no-change refresh")
        app.buttons["terminal-find"].tap()
        XCTAssertFalse(app.staticTexts["chat-search-result"].exists)
    }

    /// Waits for the search counter to read `label`, failing with the last label read.
    ///
    /// NOT `expectation(for:evaluatedWith:)`. On a loaded runner one accessibility snapshot of
    /// the chat takes seconds; that expectation follows every failed check with an element
    /// debug description (three more snapshots) and drops the read still in flight at its
    /// deadline, so the counter was judged once or twice per window while it already matched:
    /// - run 41432810441 (job 125235298176, iPhone, testSearchPaging…): after Load older
    ///   (event at t = 31.45 s) the screen recording shows "21/23" from 34.5 s to the end (the
    ///   mock answers every transcript request after the first in 3 s, `ChatUXSmoke.reply`); the
    ///   failed check at 33.02 s was followed by an 8.6 s debug description, whose own query
    ///   already returned "21/23", and the second check (41.99 s) was in flight at the deadline.
    /// - run 41402649405 (job 125137622424, iPad, testSearchPaging…): one check in 10 s
    ///   (41.55 s); the debug description it triggered, still running at the deadline, lists
    ///   "21/23".
    /// - run 41402663682 (job 125137668689, iPad, testOneLetterSearch…): after Previous (event
    ///   at 46.05 s) the recording shows "1/500+" from 46.5 s; the only check started at
    ///   47.72 s and had not returned when the 5 s ran out.
    /// The shared `poll` reads the label every 0.3 s and judges one more read after the deadline.
    /// The lookup is an `identifier ==` predicate on static texts, not a string subscript, which
    /// fetches label, value, placeholder and identifier for every element walked and so adds to
    /// the per-query cost that caused these misses.
    private func waitForSearchCount(_ app: XCUIApplication, _ label: String, timeout: TimeInterval,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let counter = app.staticTexts.matching(NSPredicate(format: "identifier == %@", "terminal-find-count")).firstMatch
        var last = "(absent)"
        let met = poll(timeout, every: 0.3) {
            guard counter.exists else { return false }
            last = counter.label
            return last == label
        }
        if !met {
            XCTFail("the search counter should read \(label), last read \(last)\n\(app.debugDescription)",
                    file: file, line: line)
        }
    }

    /// The newest page is five turns (three synthetic prompts and the mockup's two); each
    /// Load older adds a twenty-turn page, the second reaching the start of the session.
    func testSearchPagingPreservesSelectedMatchAndLoadedScope() {
        let app = launch()
        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("Synthetic question")
        let count = app.staticTexts["terminal-find-count"]
        waitForSearchCount(app, "1/3", timeout: 5)
        XCTAssertTrue(app.staticTexts["Searching loaded history"].isHittableOnScreen)
        app.buttons["Load older"].tap()
        waitForSearchCount(app, "21/23", timeout: 10)
        app.buttons["Load older"].tap()
        waitForSearchCount(app, "38/40", timeout: 10)
        XCTAssertFalse(app.buttons["Load older"].exists)
        app.buttons["terminal-refresh"].tap()
        XCTAssertTrue(app.staticTexts["Up to date"].exists(within: 15))
        XCTAssertEqual(count.label, "38/40", "Refresh must retain paged history and the same selected prompt")
        record(app, "Loaded-history search expands to all forty prompts and preserves selection across refresh")
    }

    /// The DEBUG `chat-row-renders` probe: how many chat row bodies have run (its label;
    /// polled every 250 ms, so read it after a pause).
    private func rowRenders(_ app: XCUIApplication) -> Int {
        let probe = app.descendants(matching: .any)["chat-row-renders"].firstMatch
        XCTAssertTrue(probe.exists(within: 5), "the row render probe should be on screen")
        return Int(probe.label) ?? -1
    }

    /// The row render count once the chat has stopped drawing: two probe reads 0.6 s apart
    /// (more than the probe's 250 ms poll) that agree (`waitForStable`). A baseline taken
    /// while the keyboard or a layout is still redrawing rows would charge those rows to what
    /// the test does next.
    private func settledRowRenders(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> Int {
        let renders = waitForStable(timeout: 10, interval: 0.6, accept: { $0 >= 0 }) { rowRenders(app) }
        XCTAssertTrue(renders.stable, "the chat kept drawing rows: \(renders.value)", file: file, line: line)
        return renders.value
    }

    /// TestFlight build 221 lagged on every keystroke in a long agent session: the page
    /// that holds the composer redrew the chat with each character, and the chat redrew
    /// every one of its ~650 rows. On a page shaped like that session (`HERDR_CHAT_UX_LONG_SESSION`)
    /// typing must draw no transcript row at all, with the Subagents card (and its ticking
    /// elapsed times) on screen too.
    func testTypingInTheComposerDoesNotReRenderTheTranscript() {
        let app = launch(longSession: true, subagents: true)
        XCTAssertTrue(app.staticTexts["A complete fixture response."].exists(within: 12), app.debugDescription)
        openStatusBoard(in: app)
        XCTAssertTrue(app.buttons["chat-subagents-toggle"].exists(within: 5), app.debugDescription)
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5))
        // The keyboard is up and the chat has settled over it.
        let before = settledRowRenders(app)
        XCTAssertGreaterThan(before, 0, "the chat's rows were drawn")
        // The page around the chat must not re-render either: when it did, on every keystroke,
        // SwiftUI now and then drew every row with it, past their `.equatable()` (#1532).
        let probe = app.descendants(matching: .any)["chat-row-renders"].firstMatch
        let pagesBefore = Int(probe.value as? String ?? "") ?? -1
        XCTAssertGreaterThan(pagesBefore, 0, "the probe should count the page's renders")
        let typed = "typing thirty chars into chat."
        XCTAssertEqual(typed.count, 30)
        field.typeText(typed)
        // Kept: a negative window. Typing must draw no row; this gives any row it did draw time
        // to land in the probe (polled every 250 ms) before the count is read.
        Thread.sleep(forTimeInterval: 1.5)
        let spent = rowRenders(app) - before
        XCTAssertEqual(spent, 0, "typing 30 characters re-rendered \(spent) transcript rows")
        let pages = (Int(probe.value as? String ?? "") ?? .max) - pagesBefore
        XCTAssertLessThanOrEqual(pages, 5, "typing 30 characters re-rendered the page \(pages) times")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Scrolls the chat until `element` sits well inside the transcript: clear of the floating
    /// header, and of the composer and the fade above it, so its pixels are the colours drawn. It
    /// drags toward the element, whichever side it is on; `steps` bounds how far it goes.
    private func bringIntoView(_ element: XCUIElement, in app: XCUIApplication, _ what: String, steps: Int = 8,
                               file: StaticString = #filePath, line: UInt = #line) {
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        let composer = app.descendants(matching: .any)["composer-card"].firstMatch
        for _ in 0..<steps {
            let visibleTop = visibleChatTop(app, chat)
            let visibleBottom = composer.exists ? composer.frame.minY : chat.frame.maxY
            let top = visibleTop + 48
            let bottom = visibleBottom - 48
            let frame = element.frame
            if frame.minY >= top, frame.maxY <= bottom { return }
            let middle = chatPoint(chat, y: visibleTop + (visibleBottom - visibleTop) * 0.45)
            let step = min(180, max(60, frame.minY < top ? top - frame.minY : frame.maxY - bottom))
            middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: frame.minY < top ? step : -step)))
            // The drag's scroll comes to rest before the next frame read aims the next step.
            element.waitForSettledFrame()
        }
        XCTFail("\(what) never came into view: \(element.frame)", file: file, line: line)
    }

    /// The top of the chat a reader sees. The chat runs on up under the pane's floating header
    /// (#1114): a tap above the header's foot lands on the header (the switch, Find, Refresh),
    /// not on the row beneath.
    private func visibleChatTop(_ app: XCUIApplication, _ chat: XCUIElement) -> CGFloat {
        let edge = app.descendants(matching: .any)["pane-header-edge"].firstMatch
        return edge.exists ? max(chat.frame.minY, edge.frame.maxY) : chat.frame.minY
    }

    /// A point at window height `y`, across the middle of the chat.
    private func chatPoint(_ chat: XCUIElement, y: CGFloat) -> XCUICoordinate {
        chat.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: chat.frame.width / 2, dy: y - chat.frame.minY))
    }

    /// A fast drag down from the middle of the chat a reader sees. Not `chat.swipeDown`: that
    /// starts at the frame's centre, which under the floating header and with the keyboard up
    /// sits just below the header's refresh notice.
    private func swipeChatDown(_ app: XCUIApplication) {
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        let composer = app.descendants(matching: .any)["composer-card"].firstMatch
        let top = visibleChatTop(app, chat)
        let bottom = composer.exists ? composer.frame.minY : chat.frame.maxY
        let start = chatPoint(chat, y: (top + bottom) / 2)
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 300)),
                    withVelocity: .fast, thenHoldForDuration: 0)
    }

    /// #550: the chat in omp's theme (dark-tokyo-night). Headings and each step's tool name
    /// are in the accent; code in a known language is highlighted on the theme's code ground,
    /// a language the highlighter does not know stays plain, and typing over all of it draws
    /// no transcript row (#536).
    func testChatDrawsTheThemesAccentAndSyntaxColours() throws {
        let accent: UInt32 = 0xBB9AF7, codeText: UInt32 = 0xA9B1D6, codeBackground: UInt32 = 0x16161E
        let string: UInt32 = 0x9ECE6A, comment: UInt32 = 0x51597D, function: UInt32 = 0x7AA2F7
        let number: UInt32 = 0xFF9E64, type: UInt32 = 0x0DB9D7
        let app = launch(longSession: true, environment: ["HERDR_CHAT_UX_COLOURS": "1", "HERDR_MOCK_CHAT_SHOW_DETAILS": "1"])
        let heading = app.staticTexts["Why the list jumps"]
        XCTAssertTrue(heading.exists(within: 12), app.debugDescription)
        bringIntoView(heading, in: app, "the heading")

        // The steps line just above the reply opens to rows that each name their tool.
        let toggles = app.buttons.matching(identifier: "chat-steps").allElementsBoundByIndex
        let toggle = try XCTUnwrap(toggles.filter { $0.frame.maxY <= heading.frame.minY }.max { $0.frame.minY < $1.frame.minY },
                                   app.debugDescription)
        // Under the floating header a tap above the switch's foot changes the page's mode.
        bringIntoView(toggle, in: app, "the steps toggle")
        toggle.tap()
        let read = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'chat-step' AND label == %@", "read, Reading the sort in AgentList.swift")).firstMatch
        XCTAssertTrue(read.exists(within: 5), app.debugDescription)
        for label in ["search, Searching for scrollPosition", "edit, Anchoring the list on the visible row",
                      "bash, Running the scroll tests"] {
            XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier == 'chat-step' AND label == %@", label)).firstMatch.exists,
                          "the step should read \(label): \(app.debugDescription)")
        }
        bringIntoView(read, in: app, "the read step")
        var pixels = try XCTUnwrap(ScreenPixels(app.screenshot()))
        XCTAssertGreaterThan(pixels.count(accent, in: read.frame), 15, "the step's tool name should be in the accent")

        bringIntoView(heading, in: app, "the heading")
        let swift = app.staticTexts.matching(NSPredicate(format: "identifier == 'gram-code-text' AND label CONTAINS 'resort'")).firstMatch
        XCTAssertTrue(swift.exists(within: 5), app.debugDescription)
        bringIntoView(swift, in: app, "the Swift block")
        let window = app.windows.firstMatch.frame
        // Highlighting runs off the main thread: give it a moment to land.
        for _ in 0..<10 {
            pixels = try XCTUnwrap(ScreenPixels(app.screenshot()))
            if pixels.count(string, in: swift.frame.intersection(window)) > 0 { break }
            // Kept: the poll interval between screenshots.
            Thread.sleep(forTimeInterval: 0.5)
        }
        record(app, "chat-colours")
        XCTAssertGreaterThan(pixels.count(accent, in: heading.frame), 30, "the heading should be in the accent")
        let paragraph = app.staticTexts["The re-sort moves the row under your finger."]
        XCTAssertTrue(paragraph.exists, app.debugDescription)
        XCTAssertEqual(pixels.count(accent, in: paragraph.frame), 0, "body text stays the text colour")
        let swiftFrame = swift.frame.intersection(window)
        for (colour, kind) in [(accent, "keywords"), (string, "strings"), (comment, "comments"), (function, "functions"),
                               (number, "numbers"), (type, "types"), (codeText, "plain code")] {
            XCTAssertGreaterThan(pixels.count(colour, in: swiftFrame), 8, "the Swift block should colour its \(kind)")
        }
        XCTAssertGreaterThan(pixels.count(codeBackground, in: swiftFrame), 500, "code sits on the theme's code ground")

        let bash = app.staticTexts.matching(NSPredicate(format: "identifier == 'gram-code-text' AND label CONTAINS 'git status'")).firstMatch
        let plain = app.staticTexts.matching(NSPredicate(format: "identifier == 'gram-code-text' AND label CONTAINS 'plain notes'")).firstMatch
        XCTAssertTrue(plain.exists(within: 5), app.debugDescription)
        bringIntoView(plain, in: app, "the plain block")
        bringIntoView(bash, in: app, "the bash block")
        for _ in 0..<10 {
            pixels = try XCTUnwrap(ScreenPixels(app.screenshot()))
            if pixels.count(string, in: bash.frame.intersection(window)) > 0 { break }
            // Kept: the poll interval between screenshots.
            Thread.sleep(forTimeInterval: 0.5)
        }
        record(app, "chat-colours-code")
        let bashFrame = bash.frame.intersection(window)
        for (colour, kind) in [(comment, "comment"), (function, "commands"), (string, "string")] {
            XCTAssertGreaterThan(pixels.count(colour, in: bashFrame), 8, "the bash block should colour its \(kind)")
        }
        let plainFrame = plain.frame.intersection(window)
        XCTAssertGreaterThan(pixels.count(codeText, in: plainFrame), 8, "an unknown language is drawn in the code text colour")
        for colour in [accent, string, number, function] {
            XCTAssertEqual(pixels.count(colour, in: plainFrame), 0,
                           String(format: "an unknown language stays plain, but #%06X shows", colour))
        }

        // Typing over highlighted code draws no transcript row.
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists(within: 5))
        let before = settledRowRenders(app)
        field.typeText("colours stay put while typing")
        // Kept: a negative window, as in testTypingInTheComposerDoesNotReRenderTheTranscript.
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(rowRenders(app) - before, 0, "typing re-rendered transcript rows")
    }

    /// herdrup#523 item 8: a one-letter search on a long chat froze the app until it was
    /// killed. On the large fixture it must cap the count, draw only a window of results,
    /// step through matches, and narrow to an exact count as the term grows.
    func testOneLetterSearchOnLargeChatCapsAndStaysResponsive() {
        let app = launch(large: true)
        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5))
        field.tap()
        field.typeText("e")
        let capped = { (index: Int) in "Match \(index) of 500 or more matches" }
        waitForSearchCount(app, capped(1), timeout: 10)
        XCTAssertEqual(app.state, .runningForeground)
        let results = app.staticTexts.matching(identifier: "chat-search-result")
        XCTAssertGreaterThan(results.count, 0)
        XCTAssertLessThanOrEqual(results.count, 23, "Only the selected match's neighbourhood is drawn, not every match")

        app.buttons["terminal-find-next"].tap()
        waitForSearchCount(app, capped(2), timeout: 5)
        app.buttons["terminal-find-previous"].tap()
        waitForSearchCount(app, capped(1), timeout: 5)
        app.buttons["terminal-find-previous"].tap()
        waitForSearchCount(app, capped(500), timeout: 5)
        XCTAssertEqual(app.state, .runningForeground)
        record(app, "One-letter search on a long chat caps at 500+ and wraps to the last match")

        for letter in "xample" { field.typeText(String(letter)) }
        waitForSearchCount(app, "1/480", timeout: 10)
        app.buttons["terminal-find-next"].tap()
        waitForSearchCount(app, "2/480", timeout: 5)
        XCTAssertEqual(app.state, .runningForeground)
    }

    func testQuestionSheetFitsAndExpandsContext() {
        let app = launch(pendingQuestion: true)
        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.exists(within: 5), app.debugDescription)
        field.tap()
        field.typeText("Merge #305")
        XCTAssertTrue(app.staticTexts["chat-search-result"].firstMatch.exists(within: 5))
        app.buttons["terminal-find"].tap()
        guard let open = app.buttons.matching(identifier: "chat-question-open").allElementsBoundByIndex.first(where: \.isHittableOnScreen) else {
            return XCTFail(app.debugDescription)
        }
        open.tap()
        let context = app.buttons["Show context"]
        XCTAssertTrue(context.exists(within: 5), app.debugDescription)
        record(app, "Question-first content-sized sheet")
        context.tap()
        XCTAssertTrue(app.buttons["Done"].exists)
        record(app, "Question sheet expands context without losing question state")
        context.tap()
        guard let option = app.buttons.matching(identifier: "chat-ask-option-0").allElementsBoundByIndex.first(where: \.isHittableOnScreen) else {
            return XCTFail("The pending question must remain answerable after toggling context: \(app.debugDescription)")
        }
        option.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-chosen"].firstMatch.exists(within: 10), app.debugDescription)
        XCTAssertTrue(app.buttons["Done"].exists, "Answering must not dismiss the question sheet")
        record(app, "Question answer persists in the open content-sized sheet")
        app.buttons["Done"].tap()
        record(app, "Agent surface immediately after closing the question sheet")
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["chat-note-done"].gone(within: 5), "Done must close only the question sheet")
    }

    func testRefreshFailureKeepsLoadedConversation() {
        let app = launch(failingRefresh: true)
        XCTAssertTrue(app.staticTexts["Review the table"].exists(within: 12), app.debugDescription)
        app.buttons["terminal-refresh"].tap()
        let failure = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Refresh failed:")).firstMatch
        XCTAssertTrue(failure.exists(within: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Review the table"].exists)
        record(app, "Refresh failure remains visible without removing loaded chat")
    }

    /// What the chat's Copy last wrote, from the DEBUG `chat-copy-probe` (JSON in its label).
    /// Never `UIPasteboard`: a pasteboard read raises the system paste prompt, which nothing
    /// answers in CI (see TerminalSelectionTests' lesson 2).
    private func copiedText(_ app: XCUIApplication) -> String? {
        let label = app.descendants(matching: .any)["chat-copy-probe"].firstMatch.label
        let json = (try? JSONSerialization.jsonObject(with: Data(label.utf8))) as? [String: Any]
        return json?["copied"] as? String
    }

    private func waitForCopied(_ app: XCUIApplication, _ expected: String, timeout: TimeInterval = 5,
                               file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while copiedText(app) != expected, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertEqual(copiedText(app), expected, "the clipboard write", file: file, line: line)
    }

    /// Long-presses `element` (a right click on a Mac opens the same menu) and waits for its
    /// menu's `entry`.
    private func openMenu(_ app: XCUIApplication, on element: XCUIElement, entry: String,
                         file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        element.press(forDuration: 1.2)
        let button = app.buttons[entry].firstMatch
        XCTAssertTrue(button.exists(within: 5), "the message menu offers \(entry): \(app.debugDescription)",
                      file: file, line: line)
        return button
    }

    /// Item 5 of #523: a reply's and a prompt's text can be copied and selected. The reply's
    /// menu copies it without markdown syntax, or as markdown; Select Text opens the message
    /// in a selectable text view; a fenced code block has its own Copy.
    func testMessagesCopyAndSelectText() {
        // Presentation only, so the fixture is held (`HERDR_CHAT_UX_STATIC`): each transcript
        // poll (about every 33 s) appends replies, and a chat following its tail moves the
        // pressed message up under the finger. On iPad run 41402663682 (job 125137668689) the
        // third poll landed 1.8 s before the long press on the prompt bubble; the press hit the
        // thought header below it and expanded the thought, so no menu opened.
        let app = launch(copyFixture: true, environment: ["HERDR_CHAT_UX_STATIC": "1"])
        let paragraph = app.staticTexts["Copy this reply, then paste it."].firstMatch
        XCTAssertTrue(paragraph.exists(within: 12), app.debugDescription)
        bringIntoView(paragraph, in: app, "the reply")
        XCTAssertNil(copiedText(app), "precondition: nothing copied yet")

        let codeCopy = app.buttons["gram-code-copy"].firstMatch
        XCTAssertTrue(codeCopy.exists, "a chat code block has the Gram code block's Copy: \(app.debugDescription)")
        XCTAssertTrue(app.staticTexts["swift"].exists, "a multi-line code block names its language")
        codeCopy.tap()
        expectation(for: NSPredicate(format: "label == %@", "Copied"), evaluatedWith: codeCopy)
        waitForExpectations(timeout: 5)
        record(app, "Chat code block with language header and Copy")

        let copy = openMenu(app, on: paragraph, entry: "Copy")
        XCTAssertTrue(app.buttons["Copy as Markdown"].exists, "a reply offers Copy as Markdown")
        XCTAssertTrue(app.buttons["Select Text"].exists, "a reply offers Select Text")
        record(app, "Reply message menu")
        copy.tap()
        waitForCopied(app, "Copy this reply, then paste it.\n\nlet copied = true\nprint(copied)")
        XCTAssertTrue(app.buttons["Copy as Markdown"].gone(within: 5), "the menu closes after Copy")

        openMenu(app, on: paragraph, entry: "Copy as Markdown").tap()
        waitForCopied(app, "Copy **this** reply, then *paste* it.\n\n```swift\nlet copied = true\nprint(copied)\n```")
        XCTAssertTrue(app.buttons["Select Text"].gone(within: 5), "the menu closes after Copy as Markdown")

        openMenu(app, on: paragraph, entry: "Select Text").tap()
        let textView = app.textViews["chat-select-text"]
        XCTAssertTrue(textView.exists(within: 5), app.debugDescription)
        let selectable = textView.value as? String ?? ""
        XCTAssertTrue(selectable.contains("Copy this reply, then paste it."), "the sheet shows the reply: \(selectable)")
        XCTAssertTrue(selectable.contains("let copied = true\nprint(copied)"), "the sheet shows the code: \(selectable)")
        XCTAssertFalse(selectable.contains("**"), "the sheet shows the reply as read, not its markdown: \(selectable)")
        record(app, "Select Text sheet with the reply")
        app.buttons["chat-select-text-done"].tap()
        XCTAssertTrue(textView.gone(within: 5), "Done closes the Select Text sheet")

        // A swipe-down-only loop failed here on CI (#595, #627, #632 run 42137284739): after the
        // Select Text sheet closed, the prompt sat ~2,200 pt BELOW the visible chat, and each
        // swipe down moved it further away. Scroll toward it instead.
        let bubble = app.staticTexts["Check typography and wrapped tables."].firstMatch
        XCTAssertTrue(bubble.exists(within: 5), app.debugDescription)
        bringIntoView(bubble, in: app, "the prompt bubble", steps: 24)
        let bubbleCopy = openMenu(app, on: bubble, entry: "Copy")
        XCTAssertFalse(app.buttons["Copy as Markdown"].exists, "a prompt is copied as typed, with no markdown variant")
        XCTAssertTrue(app.buttons["Select Text"].exists, "a prompt offers Select Text")
        bubbleCopy.tap()
        waitForCopied(app, "Check typography and wrapped tables.")

        // The chat's text-size control grows the code block's code too, as it does the
        // rest of the reply (GramCodeBlock's `textScale`; Gram itself keeps 1).
        app.buttons["terminal-actions"].tap()
        app.buttons["Reset"].tap()
        dismissTextSizeMenu(app)
        let code = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "let copied = true")).firstMatch
        XCTAssertTrue(code.exists(within: 5), app.debugDescription)
        let codeHeight = code.frame.height
        for _ in 0..<4 {
            app.buttons["terminal-actions"].tap()
            app.menuEntry("terminal-font-increase", label: "Increase").tap()
            dismissTextSizeMenu(app)
        }
        let deadline = Date().addingTimeInterval(5)
        while code.frame.height <= codeHeight + 4, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertGreaterThan(code.frame.height, codeHeight + 4,
                             "four text-size steps grow the chat code block's code (was \(codeHeight) pt)")
        record(app, "Chat code block follows the chat text size")
        app.buttons["terminal-actions"].tap()
        app.buttons["Reset"].tap()
        dismissTextSizeMenu(app)
    }

    // MARK: Chat column width (#523 items 2 and 12)

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    /// Polls `read` until `done` holds or `timeout` passes; returns the last reading.
    @discardableResult
    private func settle(within timeout: TimeInterval = 5, _ read: () -> CGFloat, until done: (CGFloat) -> Bool) -> CGFloat {
        var value = read()
        let deadline = Date().addingTimeInterval(timeout)
        while !done(value), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            value = read()
        }
        return value
    }

    /// A real touch drag on the column's right-edge handle: press just inside the edge (still
    /// on the handle's band, and clear of a window edge when the column is Full) at the
    /// handle's mid-height, which is the chat's, then drag `dx` points sideways.
    private func dragRightEdge(_ app: XCUIApplication, by dx: CGFloat) {
        let column = element(app, "chat-column").frame
        let handle = element(app, "chat-width-handle-right").frame
        let origin = app.frame.origin
        let start = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: column.maxX - 6 - origin.x, dy: handle.midY - origin.y))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)))
    }

    /// The Chat-mode composer card sits under the column at its width (less the card's 12 pt
    /// inset on each side), centred on it.
    private func assertComposerMatchesColumn(_ app: XCUIApplication, _ moment: String) {
        let column = element(app, "chat-column").frame
        let card = element(app, "composer-card")
        XCTAssertTrue(card.exists, app.debugDescription)
        XCTAssertEqual(card.frame.width, column.width - 24, accuracy: 2, "\(moment): the composer takes the column's width")
        XCTAssertEqual(card.frame.midX, column.midX, accuracy: 2, "\(moment): the composer is centred under the column")
    }

    /// iPhone keeps today's layout: no handles, a full-width column and composer. iPad shows
    /// both handles, named for VoiceOver.
    func testChatWidthHandlesOnlyOnRegularWidth() {
        let app = launch()
        let chat = element(app, "chat-width-area")
        let column = element(app, "chat-column")
        XCTAssertTrue(column.exists(within: 10), app.debugDescription)
        let left = element(app, "chat-width-handle-left")
        let right = element(app, "chat-width-handle-right")
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(right.exists(within: 5), app.debugDescription)
            XCTAssertTrue(left.exists, app.debugDescription)
            XCTAssertEqual(right.label, "Chat width")
            XCTAssertTrue((right.value as? String)?.hasSuffix("points") == true
                          || (right.value as? String)?.contains("points,") == true,
                          "the handle reads its width: \(String(describing: right.value))")
            if column.frame.width <= chat.frame.width - 44 {
                XCTAssertEqual(left.frame.midX, column.frame.minX, accuracy: 1, "the left handle sits on the column's edge")
                XCTAssertEqual(right.frame.midX, column.frame.maxX, accuracy: 1, "the right handle sits on the column's edge")
            } else {
                // Full (a portrait iPad's chat, under the floating sidebar, is about as wide
                // as Wide; a narrow window's is narrower): the bands stay
                // inside the chat, clear of the sidebar and the window edge.
                XCTAssertGreaterThanOrEqual(left.frame.minX, chat.frame.minX - 0.5, "the left handle stays inside the chat")
                XCTAssertLessThanOrEqual(right.frame.maxX, chat.frame.maxX + 0.5, "the right handle stays inside the chat")
                // The Agents sidebar's strip straddles its edge: the left band starts past it,
                // so a drag there resizes the chat, not the sidebar (herdrup #1128).
                let strip = app.descendants(matching: .any)["sidebar-resize-handle"].firstMatch
                if strip.exists, strip.frame.maxX > chat.frame.minX {
                    XCTAssertGreaterThanOrEqual(left.frame.minX, strip.frame.maxX - 0.5,
                                                "the left band is clear of the sidebar's: \(left.frame) vs \(strip.frame)")
                }
            }
            assertComposerMatchesColumn(app, "iPad Chat")
            record(app, "iPad chat column with its edge handles")
        } else {
            XCTAssertFalse(left.exists, "no width handles on iPhone")
            XCTAssertFalse(right.exists, "no width handles on iPhone")
            XCTAssertEqual(column.frame.width, chat.frame.width, accuracy: 1, "the phone's column spans the chat")
            let card = element(app, "composer-card")
            XCTAssertTrue(card.exists, app.debugDescription)
            XCTAssertEqual(card.frame.width, chat.frame.width - 24, accuracy: 2, "the phone's composer keeps the full width")
            record(app, "iPhone chat keeps the full-width column and composer")
        }
    }

    /// Dragging the right edge resizes the column around its centre and the composer follows;
    /// near 720 it snaps to Readable; the width survives a relaunch; a double tap resets to Wide.
    func testDraggingTheChatEdgeResizesTheColumn() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the chat width is resizable on regular width only")
        // Landscape gives the detail column room for Wide (1000) and a drag down to Readable.
        XCUIDevice.shared.orientation = .landscapeLeft
        rotated = true
        let hold = ["HERDR_COLUMN_WIDTH_READOUT_HOLD": "8"]
        let app = launch(environment: hold)
        let chat = element(app, "chat-width-area")
        let column = element(app, "chat-column")
        let right = element(app, "chat-width-handle-right")
        XCTAssertTrue(right.exists(within: 10), app.debugDescription)
        var available = settle(within: 8, { chat.frame.width }, until: { $0 > 1000 })
        // An earlier class may leave the app in a smaller window (iPadOS restores its size):
        // minimising the sidebar gives the chat the window's width.
        if available < 780 {
            let hide = app.buttons.matching(NSPredicate(format: "label == %@", "Hide sidebar")).firstMatch
            XCTAssertTrue(hide.exists(within: 5), "chat only \(available) pt wide: \(app.debugDescription)")
            hide.tap()
            minimisedSidebar = true
            available = settle(within: 8, { chat.frame.width }, until: { $0 >= 780 })
        }
        XCTAssertGreaterThanOrEqual(available, 780, "the chat needs room to drag down to Readable: \(app.debugDescription)")
        let wide = min(1000, available)
        let initial = settle({ column.frame.width }, until: { abs($0 - wide) < 0.5 })
        XCTAssertEqual(initial, wide, accuracy: 0.5, "the column starts Wide (or Full when narrower)")
        XCTAssertEqual(column.frame.midX, chat.frame.midX, accuracy: 1, "the column is centred")
        if initial <= available - 44 {
            XCTAssertEqual(right.frame.midX, column.frame.maxX, accuracy: 1, "the handle sits on the column's edge")
        }
        assertComposerMatchesColumn(app, "Wide")
        let initialMinX = column.frame.minX
        record(app, "Chat column at Wide (\(Int(initial)) pt of \(Int(available)))")

        // Inwards: both edges move in by the drag, so the column narrows by twice it and stays
        // centred. The target stays clear of Readable's snap zone.
        let shrink: CGFloat = abs(initial - 120 - 720) <= 16 ? 200 : 120
        // The width is the column's frame, not a row input: rows reflow in layout, but a drag's
        // many ticks must not re-run their bodies. One full pass of the drawn rows (at most
        // the ~40-row window) is the bound; per-tick invalidation would be many times that.
        let rendersBeforeDrag = settledRowRenders(app)
        dragRightEdge(app, by: -shrink / 2)
        let narrowed = settle({ column.frame.width }, until: { abs($0 - (initial - shrink)) <= 4 })
        XCTAssertEqual(narrowed, initial - shrink, accuracy: 4, "each point of drag narrows the column by two")
        // Kept: the window for the drag's row renders to reach the probe (polled every 250 ms);
        // reading sooner would undercount them and pass a drag that re-renders per tick.
        Thread.sleep(forTimeInterval: 0.6)
        let dragRenders = rowRenders(app) - rendersBeforeDrag
        XCTAssertLessThanOrEqual(dragRenders, 40, "a width drag re-rendered \(dragRenders) transcript rows")
        XCTAssertEqual(column.frame.minX - initialMinX, shrink / 2, accuracy: 2, "the left edge moves in with the right")
        XCTAssertEqual(column.frame.midX, chat.frame.midX, accuracy: 1, "the column stays centred")

        // Aim at 714: within 12 pt of Readable, so it lands on exactly 720.
        dragRightEdge(app, by: -(narrowed - 714) / 2)
        // The readout first, straight off the release: it stays only for the hold, and on a
        // loaded runner each frame query below can take seconds (#681, job j_7d38e2ee).
        pollLabel(app, "chat-width-readout", "the readout names Readable", timeout: 3) { $0 == "720 pt · Readable" }
        let readable = settle({ column.frame.width }, until: { abs($0 - 720) < 0.5 })
        XCTAssertEqual(readable, 720, accuracy: 0.5, "a width near 720 snaps to Readable")
        XCTAssertEqual(right.value as? String, "720 points, Readable")
        XCTAssertEqual(column.frame.midX, chat.frame.midX, accuracy: 1)
        assertComposerMatchesColumn(app, "Readable")
        record(app, "Chat column snapped to Readable with its readout")

        // Remembered: a relaunch that keeps the stored width shows Readable again.
        // Kept: time for the stored width (`@AppStorage`) to reach disk before the app is
        // killed; nothing on screen shows the write landed.
        Thread.sleep(forTimeInterval: 1)
        app.terminate()
        let again = launch(environment: hold.merging(["HERDR_MOCK_COLUMN_WIDTH": "keep"]) { _, new in new })
        let againChat = element(again, "chat-width-area")
        let againColumn = element(again, "chat-column")
        let againRight = element(again, "chat-width-handle-right")
        XCTAssertTrue(againRight.exists(within: 10), again.debugDescription)
        let kept = settle({ againColumn.frame.width }, until: { abs($0 - 720) < 0.5 })
        XCTAssertEqual(kept, 720, accuracy: 0.5, "the chosen width survives a relaunch")
        assertComposerMatchesColumn(again, "After relaunch")
        record(again, "Readable remembered across a relaunch")

        // A double tap on a handle resets to Wide (Full when the chat is narrower).
        againRight.doubleTap()
        let againWide = min(1000, againChat.frame.width)
        let reset = settle({ againColumn.frame.width }, until: { abs($0 - againWide) < 0.5 })
        XCTAssertEqual(reset, againWide, accuracy: 0.5, "a double tap resets to Wide")
        XCTAssertEqual(againColumn.frame.midX, againChat.frame.midX, accuracy: 1)
        assertComposerMatchesColumn(again, "After reset")
        if againChat.frame.width > 1000.5 {
            XCTAssertEqual(againRight.value as? String, "1000 points, Wide")
        }
        record(again, "Double tap resets the chat column to Wide")
    }

    /// A chat narrower than 760 pt, too narrow for the 560 pt minimum to leave 200 pt to drag
    /// (a portrait iPad's beside the docked chat tools: the sidebar floats over it in portrait),
    /// still narrows by 200 pt from either edge, and widens back to Full. Owner, 2026-11-12:
    /// the handles did nothing on iPhone Duo, whose chat held wide is 547 pt beside the
    /// sidebar, under the 560 pt minimum. That case is dragged on the Duo itself by
    /// Tools/ci/duo-column.sh (macserve shard duo-column), since XCUITest cannot unfold the
    /// simulator.
    func testANarrowChatStillNarrowsBy200Points() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the chat width is resizable on regular width only")
        let app = launch(environment: ["HERDR_COLUMN_WIDTH_READOUT_HOLD": "8", "HERDR_CHAT_UX_TOOLS": "1",
                                       "HERDR_CHAT_UX_STATIC": "1"])
        let chat = element(app, "chat-width-area")
        let column = element(app, "chat-column")
        let left = element(app, "chat-width-handle-left")
        let right = element(app, "chat-width-handle-right")
        XCTAssertTrue(right.exists(within: 10), app.debugDescription)
        XCTAssertTrue(left.exists, app.debugDescription)
        // The tools docked beside the chat take a sidebar's width from it.
        let wholeChat = chat.frame.width
        app.buttons["chat-tools-toggle"].tap()
        let toolsEdge = element(app, "chat-tools-resize")
        XCTAssertTrue(toolsEdge.exists(within: 5), "the tools dock beside the chat")
        // At their default width (400 pt): the stored one outlives a run.
        toolsEdge.doubleTap()
        settle({ chat.frame.width }, until: { $0 < wholeChat - 100 })
        chat.waitForSettledFrame()
        let available = chat.frame.width
        XCTAssertTrue((400..<760).contains(available),
                      "a portrait iPad's chat beside the docked tools is between 400 and 760 pt wide: \(available)")
        let full = settle({ column.frame.width }, until: { abs($0 - available) < 0.5 })
        XCTAssertEqual(full, available, accuracy: 0.5, "Wide shows as Full: the whole chat")
        record(app, "Narrow chat at Full (\(Int(available)) pt) before the drag")

        // 150 pt inwards would narrow it by 300: held to 200 below the whole width.
        let narrowest = (available - 200).rounded()
        // In the band's leading part: its trailing half lies under the tools' divider.
        let rightStart = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: right.frame.minX + 10 - app.frame.minX, dy: right.frame.midY - app.frame.minY))
        rightStart.press(forDuration: 0.2, thenDragTo: rightStart.withOffset(CGVector(dx: -150, dy: 0)))
        // The readout first, straight off the release: it stays only for the hold, and three
        // slow frame queries before it once outlasted that (#681, job j_7d38e2ee).
        pollLabel(app, "chat-width-readout", "the readout names the narrowed width", timeout: 3) {
            $0 == "\(Int(narrowest)) pt"
        }
        let narrowed = settle({ column.frame.width }, until: { abs($0 - narrowest) < 1 })
        XCTAssertEqual(narrowed, narrowest, accuracy: 1, "the right edge narrows the chat by 200 pt, past 560")
        XCTAssertEqual(column.frame.midX, chat.frame.midX, accuracy: 1, "the column stays centred")
        assertComposerMatchesColumn(app, "Narrowed")
        record(app, "Narrow chat narrowed by 200 pt from the right edge")

        // The left edge outwards widens it back to the whole chat.
        let leftStart = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: left.frame.midX - app.frame.minX, dy: left.frame.midY - app.frame.minY))
        leftStart.press(forDuration: 0.2, thenDragTo: leftStart.withOffset(CGVector(dx: -150, dy: 0)))
        let widened = settle({ column.frame.width }, until: { abs($0 - available) < 0.5 })
        XCTAssertEqual(widened, available, accuracy: 0.5, "the left edge widens it back to Full")
        record(app, "Narrow chat back at Full from the left edge")
    }

    /// Chat and Gram share one column width (#541): a width chosen in Chat is the width Gram
    /// shows, and a reset in Gram is Chat's too.
    func testChatAndGramShareTheColumnWidth() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the column width is resizable on regular width only")
        XCUIDevice.shared.orientation = .landscapeLeft
        rotated = true
        let app = launch()
        let chat = element(app, "chat-width-area")
        let column = element(app, "chat-column")
        let right = element(app, "chat-width-handle-right")
        XCTAssertTrue(right.exists(within: 10), app.debugDescription)
        let available = settle(within: 8, { chat.frame.width }, until: { $0 > 1000 })
        let wide = min(1000, available)
        let initial = settle({ column.frame.width }, until: { abs($0 - wide) < 0.5 })
        XCTAssertEqual(initial, wide, accuracy: 0.5, "the column starts Wide (or Full when narrower)")

        // Narrower by 100 pt (or onto Readable, if that is within reach of the snap).
        dragRightEdge(app, by: -50)
        let chosen = settle({ column.frame.width }, until: { $0 < initial - 50 })
        XCTAssertLessThan(chosen, initial - 50, "the drag narrows the chat column")
        record(app, "Chat column set to \(Int(chosen)) pt")

        let gramTab = app.buttons["Gram"].firstMatch
        XCTAssertTrue(gramTab.exists(within: 5), app.debugDescription)
        gramTab.tap()
        let gramColumn = element(app, "gram-column")
        // Gram's own width (its feed's scroll view runs on under the floating sidebar).
        let gramFeed = element(app, "gram-width-area")
        XCTAssertTrue(gramColumn.exists(within: 10), app.debugDescription)
        XCTAssertTrue(gramFeed.exists(within: 5), app.debugDescription)
        let expected = min(chosen, gramFeed.frame.width)
        let shown = settle({ gramColumn.frame.width }, until: { abs($0 - expected) < 0.5 })
        XCTAssertEqual(shown, expected, accuracy: 0.5, "Gram shows the width chosen in Chat")
        XCTAssertEqual(gramColumn.frame.midX, gramFeed.frame.midX, accuracy: 1, "Gram's column is centred")
        record(app, "Gram at the width chosen in Chat (\(Int(shown)) pt)")

        // The other way: a reset in Gram is Chat's width too.
        let gramRight = element(app, "gram-width-handle-right")
        XCTAssertTrue(gramRight.exists(within: 5), app.debugDescription)
        gramRight.doubleTap()
        let gramWide = min(1000, gramFeed.frame.width)
        let reset = settle({ gramColumn.frame.width }, until: { abs($0 - gramWide) < 0.5 })
        XCTAssertEqual(reset, gramWide, accuracy: 0.5, "a double tap in Gram resets to Wide")
        app.buttons["Agents"].firstMatch.tap()
        XCTAssertTrue(right.exists(within: 5), app.debugDescription)
        let chatWide = min(1000, chat.frame.width)
        let back = settle({ column.frame.width }, until: { abs($0 - chatWide) < 0.5 })
        XCTAssertEqual(back, chatWide, accuracy: 0.5, "the reset in Gram is Chat's width too")
        record(app, "Chat back at Wide after the reset in Gram")
    }

    /// Set by the width test: puts the iPad back as the other tests expect it, pass or fail.
    private var rotated = false
    private var minimisedSidebar = false

    override func tearDown() {
        if minimisedSidebar {
            let app = XCUIApplication()
            let show = app.buttons.matching(NSPredicate(format: "label == %@", "Show sidebar")).firstMatch
            if app.state == .runningForeground, show.exists { show.tap() }
            minimisedSidebar = false
        }
        if rotated {
            XCUIDevice.shared.orientation = .portrait
            rotated = false
        }
        super.tearDown()
    }
}
