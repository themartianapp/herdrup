import XCTest

/// The guest shell (#312) over GuestMockTransport: accepting an invite, a home that
/// shows only the shared agent with no Gram tab, and leaving the share.
final class GuestShellTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    func testAcceptLandsOnGuestHome() {
        let app = XCUIApplication.reused(mock: "guestaccept", acrossConfigurations: true)

        XCTAssertTrue(app.staticTexts["Jerry shared llm-opt with you"].exists(within: 10),
                      "the accept screen should say who shared which agent")
        XCTAssertTrue(app.staticTexts["plotarmordev"].exists, "the name the guest appears as should show")
        attach(app, "guest-accept")

        app.buttons["guest-accept"].tap()

        XCTAssertTrue(app.staticTexts["guest-home-title"].exists(within: 10),
                      "accepting should land on guest home")
        XCTAssertEqual(app.staticTexts["guest-home-title"].label, "Jerry's Mac Studio")
        XCTAssertTrue(app.buttons["guest-agent-row"].exists(within: 10),
                      "guest home should list the shared agent")
    }

    func testHomeShowsOnlyTheSharedAgentAndNoGram() {
        let app = XCUIApplication.reused(mock: "guest", acrossConfigurations: true)

        let row = app.buttons["guest-agent-row"]
        XCTAssertTrue(row.exists(within: 10), "the shared agent's row should render")
        XCTAssertTrue(row.label.contains("llm-opt"), "the row should be llm-opt, got \(row.label)")
        XCTAssertTrue(app.staticTexts["Shared by Jerry · 1 agent"].exists)
        // The mock agent.list also returns jarvis; only the shared agent may render.
        XCTAssertEqual(app.buttons.matching(identifier: "guest-agent-row").count, 1)
        XCTAssertFalse(app.staticTexts["jarvis"].exists, "an agent that was not shared must not render")

        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.exists(within: 5))
        XCTAssertEqual(tabs.buttons.count, 2, "without a shared Gram the tab bar holds only Agents and Settings")
        XCTAssertTrue(tabs.buttons["Agents"].exists)
        XCTAssertTrue(tabs.buttons["Settings"].exists)
        XCTAssertFalse(tabs.buttons["Gram"].exists, "no Gram tab where no owner shares Gram")
        attach(app, "guest-home")
    }

    /// A dynamic folder share (#1257) lists exactly the folder's live agents the host sends,
    /// under a subtitle naming the folder.
    func testFolderShareHomeListsTheFoldersLiveAgents() {
        let app = XCUIApplication.reused(mock: "guest",
                                           environment: ["HERDR_MOCK_GUEST_FOLDER": "1", "HERDR_MOCK_STILL": "1"], acrossConfigurations: true)

        let llm = app.buttons["guest-folder-agent-llm-opt"]
        XCTAssertTrue(llm.exists(within: 10), "the folder's llm-opt should render")
        XCTAssertTrue(app.buttons["guest-folder-agent-enyo-ui"].exists, "the folder's enyo-ui should render")
        XCTAssertTrue(app.staticTexts["Shared by Jerry · Folder Research · 2 agents"].exists,
                      "the subtitle should name the folder and count its live agents")
        XCTAssertFalse(app.staticTexts["jarvis"].exists, "an agent outside the folder must not render")
        attach(app, "guest-folder-home")
    }

    func testLeaveRemovesTheShare() {
        let app = XCUIApplication.reused(mock: "guest", acrossConfigurations: true)
        XCTAssertTrue(app.buttons["guest-agent-row"].exists(within: 10))

        // A tap on the tab bar right after launch can be swallowed while it settles, so
        // tap until the tab reports selected.
        let settingsTab = app.tabBars.firstMatch.buttons["Settings"]
        for _ in 0..<3 where !settingsTab.isSelected {
            settingsTab.tap()
            _ = poll(3, every: 0.25) { settingsTab.isSelected }
        }
        // Leave lives on Shared with you, behind the share's card.
        let card = app.buttons["guest-settings-agent-card"]
        XCTAssertTrue(card.exists(within: 10), "guest Settings should lead with the share's card")
        card.tap()
        let leave = app.buttons["guest-leave"]
        for _ in 0..<4 where leave.exists && !leave.isHittable { app.swipeUp() }
        XCTAssertTrue(leave.exists(within: 10), "Shared with you should offer Leave share")
        XCTAssertTrue(app.staticTexts["guest-settings-fingerprint"].label.hasPrefix("SHA256:"),
                      "Settings should show this phone's key fingerprint")
        attach(app, "guest-settings")
        leave.tap()

        // The confirmation's destructive button, not the row that opened it.
        let confirm = app.buttons.matching(NSPredicate(format: "label == 'Leave share' AND identifier != 'guest-leave'")).firstMatch
        XCTAssertTrue(confirm.exists(within: 5), "leaving should ask for confirmation")
        confirm.tap()

        XCTAssertTrue(app.staticTexts["guest-home-title"].gone(within: 5),
                      "leaving should close guest home")
        XCTAssertTrue(app.staticTexts["Scan pairing code"].exists(within: 5),
                      "with no machines left the phone should be back on onboarding")
        XCTAssertFalse(app.buttons["shared-machine-row"].exists, "the share should be gone")
    }

    // MARK: Settings (the real index minus what needs a machine of your own)

    /// A guest-only phone's Settings is the app's own: the share's card where the machine card
    /// sits, Your own machine, Preferences, Help and About, and nothing that needs a machine.
    func testSettingsIsTheRealIndexWithoutOwnMachineSections() throws {
        let app = openGuestSettings()
        let card = app.buttons["guest-settings-agent-card"]
        XCTAssertTrue(card.exists(within: 10), "the share's card should lead Settings")
        XCTAssertTrue(card.label.contains("llm-opt") && card.label.contains("Jerry"),
                      "the card should name the agent and who shared it, got \(card.label)")
        for label in ["YOUR OWN MACHINE", "PREFERENCES", "HELP"] {
            XCTAssertTrue(app.staticTexts[label].exists, "Settings should show \(label)")
        }
        XCTAssertTrue(app.buttons["guest-settings-connect-own-machine"].exists)
        XCTAssertTrue(app.buttons["settings-omp-opens-in"].exists || app.staticTexts["omp agents open in"].exists,
                      "Preferences should keep its rows")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Report a bug'")).firstMatch.exists,
                      "Help should keep Report a bug")
        attach(app, "guest-settings-index")

        for hidden in ["settings-machine-card", "settings-suggestion-update", "settings-suggestion-exhausted"] {
            XCTAssertFalse(app.buttons[hidden].exists, "a guest's Settings must not show \(hidden)")
        }
        for hidden in ["YOUR HERD", "Accounts", "Shared access", "Notifications", "Typing latency"] {
            XCTAssertFalse(app.staticTexts[hidden].exists, "a guest's Settings must not show \(hidden)")
        }
        XCTAssertFalse(app.buttons["guest-leave"].exists, "Leave sits behind the share's card")

        let usage = app.buttons["settings-usage-count"]
        for _ in 0..<5 where !usage.exists || !usage.isHittable { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["ABOUT"].exists, "Settings should end with About")
        XCTAssertTrue(usage.exists, "About should keep the usage-count switch")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Privacy Policy'")).firstMatch.exists)
        attach(app, "guest-settings-about")

        // The omp menu open, Chat checked, in the result bundle (#1046). This test also runs in
        // the iPad shard, where the menu opens as a popover over the wide Settings. Choosing the
        // checked Chat closes it and changes nothing.
        let picker = app.buttons["settings-omp-opens-in"]
        for _ in 0..<6 where !picker.exists || !picker.isHittable { app.swipeDown() }
        XCTAssertTrue(picker.isHittable, "the omp picker should be on screen")
        XCTAssertEqual(picker.value as? String, "Chat", "Chat should be the default")
        // The open menu is a collection view holding its Chat and Terminal items (iOS 27, iPhone
        // and iPad). None is on screen before the tap, so the app's other Chat and Terminal
        // buttons (a guest page's tabs, an agent's Chat | Terminal switch, a topic's Terminal
        // beside Settings on the iPad) can never pass for an item, whatever their identifier.
        let button = NSNumber(value: XCUIElement.ElementType.button.rawValue)
        let menus = app.collectionViews
            .containing(NSPredicate(format: "elementType == %@ AND label == 'Chat'", button))
            .containing(NSPredicate(format: "elementType == %@ AND label == 'Terminal'", button))
        let menuItem = { (label: String) in
            menus.buttons.matching(NSPredicate(format: "label == %@", label))
                .allElementsBoundByIndex.first { $0.isHittableOnScreen }
        }
        XCTAssertEqual(menus.count, 0, "nothing should offer Chat and Terminal before the menu opens")
        // The menu itself, not its items: a menu still open with a changed item list would no
        // longer match the query above, and pass for closed.
        let menu = try XCTUnwrap(MenuContainer.open(by: picker, in: app), "the omp picker should open a menu")
        XCTAssertTrue(poll(5, every: 0.2) { menus.count == 1 && menuItem("Terminal") != nil && menuItem("Chat") != nil },
                      "the menu should offer Chat and Terminal")
        attach(app, "guest-settings-omp-menu-open-index")
        let chat = try XCTUnwrap(menuItem("Chat"), "the menu's Chat should be hittable")
        chat.tap()
        XCTAssertTrue(menu.waitForClosed(), "choosing Chat should close the menu")
        XCTAssertEqual(picker.value as? String, "Chat", "choosing the checked item changes nothing")
    }

    /// The share's card opens Shared with you: the share, this phone's key and Leave.
    func testShareCardOpensSharedWithYou() {
        let app = openGuestSettings()
        let card = app.buttons["guest-settings-agent-card"]
        XCTAssertTrue(card.exists(within: 10))
        card.tap()
        XCTAssertTrue(app.staticTexts["Shared by Jerry"].exists(within: 10),
                      "Shared with you should say who shared the agent")
        XCTAssertTrue(app.staticTexts["guest-settings-fingerprint"].exists(within: 10))
        XCTAssertTrue(app.staticTexts["guest-settings-fingerprint"].label.hasPrefix("SHA256:"))
        XCTAssertTrue(app.staticTexts["You appear as"].exists)
        XCTAssertTrue(app.buttons["guest-leave"].exists, "Shared with you should offer Leave share")
        attach(app, "guest-settings-shared-with-you")

        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(card.exists(within: 10), "Back should return to the Settings index")
    }

    /// #735: a guest's Settings › Text size › Terminal text is the guest's own size, the one
    /// the shared pane shows; the owner's `terminal.fontSize` stays where it was.
    func testGuestTerminalTextSizeChangesTheSharedPaneOnly() {
        let app = openGuestSettings()
        let textSize = app.staticTexts["Text size"].firstMatch
        for _ in 0..<4 where !textSize.exists || !textSize.isHittable { app.swipeUp() }
        XCTAssertTrue(textSize.exists(within: 10), "Preferences should offer Text size")
        textSize.tap()

        let value = app.staticTexts["settings-terminal-font-value"]
        XCTAssertTrue(value.exists(within: 10), "Text size should show the terminal text size")
        XCTAssertEqual(value.label, "12.5 pt", "a guest starts from the guest default")
        let increase = app.buttons["settings-terminal-font-increase"]
        increase.tap()
        XCTAssertTrue(poll(3, every: 0.2) { value.label == "13.5 pt" }, "A+ should step the shown size, got \(value.label)")
        increase.tap()
        XCTAssertTrue(poll(3, every: 0.2) { value.label == "14.5 pt" }, "A+ should step the shown size, got \(value.label)")
        let owner = app.descendants(matching: .any)["settings-owner-terminal-font"]
        XCTAssertTrue(owner.exists(within: 5), "the DEBUG owner-size probe should exist")
        XCTAssertEqual(owner.label, "12.5", "a guest's Terminal text must not move the owner's terminal.fontSize")
        attach(app, "guest-settings-text-size")

        let inTabBar = app.tabBars.firstMatch.buttons["Agents"]
        let agentsTab = inTabBar.exists ? inTabBar : app.buttons["Agents"].firstMatch
        for _ in 0..<3 where !agentsTab.isSelected {
            agentsTab.tap()
            _ = poll(3, every: 0.25) { agentsTab.isSelected }
        }
        let row = app.buttons["guest-agent-row"]
        XCTAssertTrue(row.exists(within: 10))
        row.tap()
        let probe = app.descendants(matching: .any)["terminal-grid-probe"]
        XCTAssertTrue(poll(10, every: 0.25) { probe.exists && probe.label.contains("font=14.5") },
                      "the shared pane should show the size set in Settings: \(probe.exists ? probe.label : "no probe")")
    }

    /// #735: Settings' "omp agents open in" is shown to guests and decides where a shared omp
    /// agent opens: with Terminal chosen, the pane opens on Terminal, Chat still a tab away.
    func testGuestOmpOpensInTerminalWhenSettingsSaySo() {
        let app = openGuestSettings(environment: ["HERDR_MOCK_GUEST_CHAT": "1"])
        let picker = app.buttons["settings-omp-opens-in"]
        XCTAssertTrue(picker.exists(within: 10), "guest Settings should offer the omp default")
        for _ in 0..<6 where !app.frame.contains(picker.frame) { app.swipeUp() }
        XCTAssertEqual(picker.value as? String, "Chat", "Chat should be the default")
        // As in ChatViewTests.testSettingsDefaultDecidesWhereOmpOpens: tap the item once it is
        // hittable, and reopen the menu if the first choice did not take.
        for _ in 0..<2 where picker.value as? String != "Terminal" {
            picker.tap()
            let terminalChoice = app.buttons["Terminal"].firstMatch
            XCTAssertTrue(poll(5, every: 0.2) {
                terminalChoice.exists && !terminalChoice.frame.isEmpty && terminalChoice.isHittable
            }, "the menu should offer Terminal")
            // The open menu, Chat checked, in the result bundle (#1046). This test runs on
            // iPhone; testSettingsIsTheRealIndexWithoutOwnMachineSections attaches it on iPad.
            attach(app, "guest-settings-omp-menu-open")
            terminalChoice.tap()
            _ = poll(3, every: 0.3) { picker.value as? String == "Terminal" }
        }
        XCTAssertEqual(picker.value as? String, "Terminal", "the picker should now read Terminal")

        let inTabBar = app.tabBars.firstMatch.buttons["Agents"]
        let agentsTab = inTabBar.exists ? inTabBar : app.buttons["Agents"].firstMatch
        for _ in 0..<3 where !agentsTab.isSelected {
            agentsTab.tap()
            _ = poll(3, every: 0.25) { agentsTab.isSelected }
        }
        let row = app.buttons["guest-agent-row"]
        XCTAssertTrue(row.exists(within: 10))
        row.tap()
        // The Chat tab appears once the host's capabilities say it serves the transcript: the
        // moment the pane used to switch to Chat.
        let chatTab = app.buttons["guest-tab-chat"]
        XCTAssertTrue(chatTab.exists(within: 12), "a shared omp agent should still offer Chat")
        let terminalTab = app.buttons["guest-tab-terminal"]
        XCTAssertTrue(poll(2, every: 0.2) { terminalTab.isSelected } && !chatTab.isSelected,
                      "with Terminal chosen, the shared omp agent should open on Terminal")
        // Kept: a negative window. The pane must not switch to Chat after opening; this gives a
        // late switch time to land before the tab is read again.
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(terminalTab.isSelected, "the pane must not switch to Chat after opening")
        XCTAssertFalse(app.descendants(matching: .any)["chat-view"].firstMatch.exists)
        attach(app, "guest-omp-opens-in-terminal")

        chatTab.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.exists(within: 8),
                      "Chat stays a tab away")
    }

    /// Connect your own machine closes the share onto the machine list with its own-machine
    /// setup open, whose Scan reaches pairing (and its Paste).
    func testConnectYourOwnMachineReachesPairing() {
        let app = openGuestSettings()
        let connect = app.buttons["guest-settings-connect-own-machine"]
        XCTAssertTrue(connect.exists(within: 10))
        connect.tap()

        let scan = app.buttons["Scan pairing code"]
        XCTAssertTrue(scan.exists(within: 10),
                      "Connect your own machine should open the machine list's pairing setup")
        XCTAssertTrue(app.buttons["shared-machine-row"].exists, "the share should stay in the list")
        attach(app, "guest-settings-connect-own-machine")
        scan.tap()
        XCTAssertTrue(app.navigationBars["Scan to connect"].exists(within: 10),
                      "Scan pairing code should open the pairing sheet")
        XCTAssertTrue(app.buttons["pairing-paste-button"].exists(within: 5)
                      || app.buttons["Paste"].firstMatch.exists, "pairing should offer Paste")
    }

    /// Several shares on one machine open their Settings in a sheet over the share list;
    /// Connect your own machine closes it and reaches pairing (#666), which RootView presents
    /// under the sheet.
    func testConnectYourOwnMachineReachesPairingFromTheMultiShareSheet() {
        let app = launchMachine()
        let settingsTab = app.tabBars.firstMatch.buttons["Settings"]
        for _ in 0..<3 where !settingsTab.isSelected {
            settingsTab.tap()
            _ = poll(3, every: 0.25) { settingsTab.isSelected }
        }
        let share = app.buttons.matching(identifier: "guest-share-row").firstMatch
        XCTAssertTrue(share.exists(within: 10), "Settings should list the machine's shares")
        share.tap()
        let card = app.buttons["guest-settings-agent-card"]
        XCTAssertTrue(card.exists(within: 10), "a share's Settings should open in its sheet")
        let connect = app.buttons["guest-settings-connect-own-machine"]
        XCTAssertTrue(connect.exists(within: 10))
        attach(app, "guest-settings-multi-share-sheet")
        connect.tap()

        let scan = app.buttons["Scan pairing code"]
        XCTAssertTrue(scan.exists(within: 10),
                      "Connect your own machine should close the sheet onto the machine list's pairing setup")
        scan.tap()
        XCTAssertTrue(app.navigationBars["Scan to connect"].exists(within: 10),
                      "Scan pairing code should open the pairing sheet")
    }

    /// A share opened over an owner session (an accepted invite, a tapped guest push): Connect
    /// your own machine closes the share onto the owner's home and opens the pairing sheet,
    /// rather than leaving a request the machine list never sees.
    func testConnectYourOwnMachineOverAnOwnerSessionOpensPairing() {
        let app = openGuestSettings(environment: ["HERDR_MOCK_OWNER_SESSION": "1"])
        let connect = app.buttons["guest-settings-connect-own-machine"]
        XCTAssertTrue(connect.exists(within: 10))
        connect.tap()

        XCTAssertTrue(app.navigationBars["Scan to connect"].exists(within: 10),
                      "Connect your own machine should open the pairing sheet over the owner's home")
        XCTAssertTrue(app.buttons["pairing-paste-button"].exists(within: 5)
                      || app.buttons["Paste"].firstMatch.exists, "pairing should offer Paste")
        attach(app, "guest-settings-connect-own-machine-owner-session")
        app.buttons["Cancel"].tap()
        let gram = app.tabBars.firstMatch.buttons["Gram"]
        XCTAssertTrue(gram.exists(within: 10), "the owner's home should be under the sheet")
        XCTAssertFalse(app.buttons["guest-settings-agent-card"].exists, "the share should be closed")
    }

    /// Guest home's Settings tab. The iPad draws its tab bar at the top, where the item may
    /// not sit under a tab bar element, so fall back to the button by its label.
    private func openGuestSettings(environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication.reused(mock: "guest", environment: environment, acrossConfigurations: true)
        XCTAssertTrue(app.buttons["guest-agent-row"].exists(within: 10))
        let inTabBar = app.tabBars.firstMatch.buttons["Settings"]
        let settingsTab = inTabBar.exists ? inTabBar : app.buttons["Settings"].firstMatch
        for _ in 0..<3 where !settingsTab.isSelected {
            settingsTab.tap()
            _ = poll(3, every: 0.25) { settingsTab.isSelected }
        }
        return app
    }

    // MARK: Removing a share from its row (the `guestmachine` mock)

    /// Three shares on one machine: llm-opt (idle), enyo-ui (idle) and a second enyo-ui whose
    /// terminal is gone, so its row reads "Agent unavailable" though the share still exists.
    /// `HERDR_MOCK_STILL` keeps llm-opt idle: a WORKING pulse never lets the app go idle.
    private func launchMachine() -> XCUIApplication {
        let app = XCUIApplication.reused(mock: "guestmachine", environment: ["HERDR_MOCK_STILL": "1"], acrossConfigurations: true)
        XCTAssertTrue(poll(15, every: 0.25) { rows(app).count == 3 }, "the machine should list its three shares")
        return app
    }

    private func rows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(identifier: "guest-agent-row")
    }

    /// The confirmation's destructive button: neither a row's Remove share nor the menu item.
    private func confirmRemoval(_ app: XCUIApplication, of agent: String) {
        XCTAssertTrue(app.staticTexts["Remove \(agent)?"].exists(within: 10),
                      "removing should ask for confirmation")
        let confirm = app.buttons.matching(
            NSPredicate(format: "label == 'Remove share' AND identifier != 'guest-remove-share'")).firstMatch
        XCTAssertTrue(confirm.exists(within: 5))
        confirm.tap()
    }

    func testUnavailableSharedAgentIsRemovedFromItsRow() {
        let app = launchMachine()
        let unavailable = rows(app).matching(NSPredicate(format: "label CONTAINS 'Agent unavailable'"))
        XCTAssertTrue(poll(15, every: 0.25) { unavailable.count == 1 }, "the gone enyo-ui should read Agent unavailable")

        // Settings tells the two enyo-ui shares apart by their status.
        let settingsTab = app.tabBars.firstMatch.buttons["Settings"]
        for _ in 0..<3 where !settingsTab.isSelected {
            settingsTab.tap()
            _ = poll(3, every: 0.25) { settingsTab.isSelected }
        }
        let shares = app.buttons.matching(identifier: "guest-share-row")
        let enyo = shares.matching(NSPredicate(format: "label CONTAINS 'enyo-ui'"))
        XCTAssertTrue(poll(10, every: 0.25) { enyo.count == 2 }, "Settings should list both enyo-ui shares")
        XCTAssertTrue(poll(10, every: 0.25) {
            enyo.matching(NSPredicate(format: "label CONTAINS 'unavailable'")).count == 1
                && enyo.matching(NSPredicate(format: "label CONTAINS 'idle'")).count == 1
        }, "each enyo-ui share should show its status, got \(enyo.allElementsBoundByIndex.map(\.label))")
        attach(app, "guest-settings-share-statuses")

        let agentsTab = app.tabBars.firstMatch.buttons["Agents"]
        for _ in 0..<3 where !agentsTab.isSelected {
            agentsTab.tap()
            _ = poll(3, every: 0.25) { agentsTab.isSelected }
        }
        let remove = app.buttons["guest-remove-share"]
        XCTAssertTrue(remove.exists(within: 10), "an unavailable agent's row should offer Remove share")
        XCTAssertEqual(app.buttons.matching(identifier: "guest-remove-share").count, 1,
                       "only the unavailable row shows the button")
        attach(app, "guest-unavailable-row-remove")
        remove.tap()
        confirmRemoval(app, of: "enyo-ui")

        XCTAssertTrue(poll(10, every: 0.25) { rows(app).count == 2 }, "the removed share's row should go")
        XCTAssertEqual(unavailable.count, 0, "the unavailable share is the one removed")
        XCTAssertTrue(app.staticTexts["Shared by Jerry · 2 agents"].exists(within: 5))
    }

    func testContextMenuRemovesAShare() {
        let app = launchMachine()
        let llm = rows(app).matching(NSPredicate(format: "label CONTAINS 'llm-opt'")).firstMatch
        XCTAssertTrue(llm.exists(within: 10))
        XCTAssertTrue(poll(10, every: 0.25) { llm.label.contains("idle") }, "llm-opt should have loaded, got \(llm.label)")

        llm.press(forDuration: 1.0)
        let item = app.buttons.matching(
            NSPredicate(format: "label == 'Remove share' AND identifier != 'guest-remove-share'")).firstMatch
        XCTAssertTrue(item.exists(within: 5), "long-press should offer Remove share")
        attach(app, "guest-row-context-menu")
        item.tap()
        confirmRemoval(app, of: "llm-opt")

        XCTAssertTrue(poll(10, every: 0.25) { rows(app).count == 2 }, "the removed share's row should go")
        XCTAssertFalse(llm.exists, "llm-opt is the share removed")
    }

    /// On a machine with several shares, a folder share is a closed folder row like a folder
    /// in the owner's list: its members show only once a tap opens it, and each opens its
    /// own pane.
    func testMachineHomeShowsAFolderShareAsAFolderRow() {
        let app = XCUIApplication.reused(mock: "guestmachine",
                                           environment: ["HERDR_MOCK_STILL": "1", "HERDR_MOCK_GUEST_FOLDER": "1"], acrossConfigurations: true)
        let folder = app.buttons["guest-folder-header-research"]
        XCTAssertTrue(folder.exists(within: 15), "the folder share should render as a folder row")
        XCTAssertTrue(poll(10, every: 0.25) { folder.label.contains("Research, 2 agents") },
                      "the row should name the folder and count its live agents, got \(folder.label)")
        XCTAssertTrue((folder.value as? String)?.hasPrefix("collapsed") == true,
                      "the folder share starts closed, got \(String(describing: folder.value))")
        let llm = app.buttons["guest-folder-agent-llm-opt"]
        XCTAssertFalse(llm.exists, "a closed folder hides its members")
        attach(app, "guest-machine-folders")

        folder.tap()
        XCTAssertTrue(llm.exists(within: 5), "opening the folder should list its llm-opt")
        XCTAssertTrue(app.buttons["guest-folder-agent-enyo-ui"].exists, "opening the folder should list its enyo-ui")
        XCTAssertTrue(poll(5, every: 0.25) { (folder.value as? String)?.hasPrefix("expanded") == true },
                      "the folder row should read expanded once open")
        attach(app, "guest-machine-folder-open")

        llm.tap()
        XCTAssertTrue(app.descendants(matching: .any)["guest-actions"].exists(within: 10),
                      "a member of the open folder should open its pane")
    }
}
