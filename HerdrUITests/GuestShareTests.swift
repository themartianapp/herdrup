import UIKit
import XCTest

/// The owner's guest-access flow over the stateful `share` / `sharedaccess` mocks: sharing an
/// agent from its ••• menu, the one link that results, and stopping or cancelling from
/// Settings → Shared. Each case also attaches a screenshot of the screen it proves.
final class GuestShareTests: XCTestCase {
    private var app: XCUIApplication!
    /// How long a screen may take to react to an action. Generous because on a busy shared
    /// simulator host a single XCUITest step has taken over a minute; only the final state
    /// matters here, not the latency.
    private static let actionTimeout: TimeInterval = 30

    override func setUp() {
        continueAfterFailure = false
    }

    /// The app stays running: the next test resets it (`XCUIApplication.reused`) or a fresh
    /// launch replaces it.
    override func tearDown() {
        app = nil
    }

    /// `still` makes llm-opt idle: the WORKING pill's endless pulse keeps the app from ever
    /// going idle, which costs a minute per XCUITest action. Only the screenshot keeps it.
    private func launch(_ mode: String, ownerName: String = "Jerry", pendingInvite: Bool = false,
                        still: Bool = true, environment: [String: String] = [:]) {
        var launchEnvironment = ["HERDR_MOCK_OWNER_NAME": ownerName].merging(environment) { _, new in new }
        if still { launchEnvironment["HERDR_MOCK_STILL"] = "1" }
        if pendingInvite { launchEnvironment["HERDR_MOCK_GUEST_INVITE"] = "1" }
        app = XCUIApplication.reused(mock: mode, environment: launchEnvironment, acrossConfigurations: true)
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func text(containing needle: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", needle)).firstMatch
    }

    /// No settle wait: UI tests run with animations off, so sheets and rows are already in
    /// place by the time the caller's own waits pass. The shots are receipts, not assertions.
    private func shoot(_ name: String) {
        attach(XCUIScreen.main.screenshot(), name)
    }

    private func openShareSheet() {
        let menu = element("terminal-actions")
        XCTAssertTrue(menu.exists(within: 20), "the pane header never rendered")
        let item = app.buttons["Share with someone"]
        for _ in 0..<3 where !item.exists {
            menu.tap()
            _ = item.exists(within: 3)
        }
        // The item exists while the menu is still animating in, with no frame yet; tapping it then
        // fails "Activation point invalid" (#1070 iphone-app, 2026-12-04 09:32).
        XCTAssertTrue(item.waitForHittable(timeout: 3), "••• should offer Share with someone")
        item.tap()
        XCTAssertTrue(element("guest-share-name").exists(within: Self.actionTimeout), "share sheet did not open")
    }

    /// The link's QR is up and the sheet has stopped moving. Create link leaves the keyboard
    /// up for a moment, holding the sheet high; a tap or swipe aimed then misses, because the
    /// sheet drops under it (#1389 iphone-app: j_f7ae7c61 Copy link, j_a4375f69 swipe to close).
    private func waitForInvite(_ message: String) {
        let qr = element("guest-invite-qr")
        XCTAssertTrue(qr.exists(within: Self.actionTimeout), message)
        XCTAssertTrue(app.keyboards.firstMatch.gone(within: Self.actionTimeout), "the invite must drop the keyboard")
        qr.waitForSettledFrame()
    }

    private func typeGuestName(_ name: String) {
        let field = element("guest-share-name")
        field.tap()
        field.typeText(name)
    }

    // MARK: Share + invite

    /// The design's frames (mock row 1) with llm-opt WORKING, for the owner-*.png screenshots.
    /// Opt-in (`TEST_RUNNER_HERDR_CAPTURE_GUEST_SCREENS=1`): the WORKING pill's endless pulse
    /// keeps the app from idling, so every action here waits out XCUITest's 60 s idle timeout
    /// and the capture takes over ten minutes, which the CI iPhone round cannot afford. The
    /// same flows are proven quickly by the tests below.
    func testCaptureShareScreens() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HERDR_CAPTURE_GUEST_SCREENS"] == "1",
                          "screenshot capture only; set TEST_RUNNER_HERDR_CAPTURE_GUEST_SCREENS=1")
        launch("share", still: false)
        XCTAssertTrue(text(containing: "Shared with plotarmordev").exists(within: 30))
        shoot("owner-4-chip")
        openShareSheet()
        typeGuestName("plotarmordev\n")
        shoot("owner-1-share")
        element("guest-share-create").tap()
        XCTAssertTrue(element("guest-invite-qr").exists(within: 30))
        shoot("owner-2-invite")
    }

    func testShareShowsTheLabelThenCreatesAnInviteWithQRAndLinks() {
        launch("share")
        // The chip names the guest who already holds llm-opt.
        XCTAssertTrue(text(containing: "Shared with plotarmordev").exists(within: 20),
                      "the pane header should say who the agent is shared with")

        openShareSheet()
        XCTAssertFalse(element("guest-owner-name").exists, "a known owner name must not be asked again")
        let create = element("guest-share-create")
        XCTAssertFalse(create.isEnabled, "Create link needs a name first")
        XCTAssertFalse(text(containing: "MCP address").exists, "signed out, the link is for the browser only")
        XCTAssertTrue(text(containing: "Can't type into the terminal").exists, "one line says what they can do")
        element("guest-share-access").tap()
        XCTAssertTrue(text(containing: "Send messages and files").exists(within: Self.actionTimeout),
                      "a tap opens the details")

        typeGuestName("plotarmordev")
        XCTAssertTrue(text(containing: "plotarmordev (via HerdrUp):").exists(within: Self.actionTimeout),
                      "the preview must show the exact label the agent will see")
        XCTAssertTrue(create.isEnabled)

        create.tap()
        waitForInvite("no QR code after Create link")
        XCTAssertTrue(app.staticTexts["Link for plotarmordev"].exists)
        XCTAssertTrue(text(containing: "Works once. Expires on").exists)
        XCTAssertTrue(text(containing: "Chat only. ").exists, "the link says why AI apps are left out")
        XCTAssertTrue(text(containing: "Jerry's Mac Studio").exists)
        XCTAssertTrue(element("guest-invite-send").exists, "Send… (share sheet) is missing")
        let copy = element("guest-invite-copy")
        copy.tap()
        XCTAssertTrue(app.buttons["Copied"].exists(within: Self.actionTimeout), "Copy link gave no feedback")
    }

    /// Signed in, the one link also works in AI apps, and the sheet says how to use it.
    func testTheOneLinkAlsoWorksInAIApps() {
        launch("share", environment: ["HERDR_MOCK_SHARE_LINKS": "1"])
        openShareSheet()
        XCTAssertTrue(text(containing: "any AI app that takes an MCP address").exists)
        typeGuestName("plotarmordev")
        element("guest-share-create").tap()
        waitForInvite("no QR code after Create link")
        XCTAssertTrue(text(containing: "pastes it into an AI app as the MCP address").exists)
        XCTAssertFalse(text(containing: "Chat only.").exists)
        XCTAssertTrue(element("guest-invite-copy").exists && element("guest-invite-send").exists)
        shoot("owner-link-ai-apps")
    }

    func testAnInvalidNameIsRejectedBeforeAnythingIsSent() {
        launch("share")
        openShareSheet()
        typeGuestName("-bad name")
        XCTAssertTrue(element("guest-share-name-error").exists(within: Self.actionTimeout),
                      "a name the daemon would reject must be flagged")
        XCTAssertFalse(element("guest-share-create").isEnabled)

        // 33 characters: one over the daemon's limit.
        let field = element("guest-share-name")
        field.clearAndType(String(repeating: "a", count: 33))
        XCTAssertFalse(element("guest-share-create").isEnabled, "33 characters exceeds the name rule")
        field.clearAndType(String(repeating: "a", count: 32))
        XCTAssertTrue(element("guest-share-create").isEnabled, "32 characters is allowed")
        XCTAssertFalse(element("guest-share-name-error").exists)
    }

    func testFirstShareAsksForTheOwnersNameOnce() {
        launch("share", ownerName: "-")
        openShareSheet()
        let owner = element("guest-owner-name")
        XCTAssertTrue(owner.exists, "the first share must ask for Your name")
        typeGuestName("plotarmordev")
        XCTAssertFalse(element("guest-share-create").isEnabled, "the invite needs the owner's name")

        owner.tap()
        owner.typeText("Jerry")
        let create = element("guest-share-create")
        XCTAssertTrue(create.isEnabled, "typing the owner's name must enable the invite")
        create.tap()
        waitForInvite("creating the invite must show its QR")

        // Close and share again: the name is remembered.
        // The QR is there while the keyboard still holds the sheet at full height, and a swipe
        // then only brings the sheet back to its own height (#1380 iphone-app, 2026-12-22).
        XCTAssertTrue(app.keyboards.firstMatch.gone(within: Self.actionTimeout), "the invite must drop the keyboard")
        let invite = element("guest-invite-qr")
        invite.waitForSettledFrame()
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(invite.gone(within: Self.actionTimeout), "swiping down must close the invite")
        openShareSheet()
        XCTAssertFalse(element("guest-owner-name").exists, "Your name must only be asked the first time")
    }

    // MARK: Shared

    private func openSharedAccess() {
        let row = app.staticTexts["Shared"].firstMatch
        XCTAssertTrue(row.exists(within: 20), "Settings should list Shared")
        row.tap()
        XCTAssertTrue(text(containing: "PEOPLE").exists(within: Self.actionTimeout), "Shared did not open")
    }

    /// Opens a PEOPLE row's page, where the guest's agents, devices and removal live.
    private func openPerson(_ name: String) {
        let row = element("guest-person-\(name)")
        XCTAssertTrue(row.exists(within: Self.actionTimeout), "\(name) should be listed")
        row.tap()
        XCTAssertTrue(element("guest-person-header").exists(within: Self.actionTimeout), "\(name)'s page did not open")
    }

    /// Stop sharing on the open person page: opens the sheet that lists what ends, and returns
    /// its button.
    private func openStopSheet(_ name: String) -> XCUIElement {
        let remove = element("guest-person-remove")
        XCTAssertTrue(remove.exists(within: Self.actionTimeout))
        reveal(remove)
        remove.tap()
        let confirm = element("guest-confirm-remove")
        XCTAssertTrue(confirm.exists(within: Self.actionTimeout), "stopping must ask first")
        XCTAssertTrue(app.staticTexts["Stop sharing with \(name)?"].exists)
        return confirm
    }

    /// Ends everything shared with the person of the open page; the page closes.
    private func stopSharing(_ name: String, shot: String? = nil) {
        let confirm = openStopSheet(name)
        if let shot { shoot(shot) }
        reveal(confirm)
        confirm.tap()
        XCTAssertTrue(confirm.gone(within: Self.actionTimeout), "the sheet closes once everything ended")
        XCTAssertTrue(element("guest-person-header").gone(within: Self.actionTimeout),
                      "the page closes once \(name) is gone")
    }

    func testSharedAccessListsPeopleAndTheActivityLog() {
        launch("sharedaccess")
        openSharedAccess()
        XCTAssertTrue(element("guest-person-plotarmordev").exists(within: Self.actionTimeout))
        XCTAssertTrue(text(containing: "llm-opt on Jerry's Mac Studio").exists)
        XCTAssertTrue(text(containing: "Only this device · iPhone").exists, "a share from before accounts is one device")
        XCTAssertTrue(text(containing: "active · 2 min ago").exists)

        // The log, newest first: upload, prompt, joined.
        let entries = app.descendants(matching: .any).matching(identifier: "guest-log-entry")
        XCTAssertEqual(entries.count, 3)
        XCTAssertTrue(entries.element(boundBy: 0).label.contains("prompt-set-v2.jsonl"))
        XCTAssertTrue(entries.element(boundBy: 1).label.contains("rerun the TensorFold bench"))
        XCTAssertTrue(entries.element(boundBy: 2).label.contains("Accepted your invite"))
        shoot("owner-3-shared-access")

        openPerson("plotarmordev")
        XCTAssertTrue(element("guest-device-iPhone").label.contains("SHA256:9f3a·e71c·04bd·c21e"),
                      "the device's key fingerprint must be shown")
    }

    func testRevokeAsksFirstThenRemovesThePersonAndLogsIt() {
        launch("sharedaccess")
        openSharedAccess()
        openPerson("plotarmordev")
        stopSharing("plotarmordev", shot: "owner-5-revoke-confirm")

        XCTAssertTrue(text(containing: "Nobody has access").exists(within: Self.actionTimeout))
        XCTAssertFalse(element("guest-person-plotarmordev").exists)
        XCTAssertTrue(text(containing: "Access revoked").exists(within: Self.actionTimeout),
                      "the revoke must show up in the activity log")
    }

    func testCancellingAPendingInviteRemovesIt() {
        launch("sharedaccess", pendingInvite: true)
        openSharedAccess()
        let cancel = element("guest-cancel-sam")
        XCTAssertTrue(cancel.exists(within: Self.actionTimeout), "the unopened link should be listed")
        XCTAssertTrue(text(containing: "Link not opened yet").exists)
        shoot("owner-6-pending-invite")
        XCTAssertTrue(poll(Self.actionTimeout, every: 0.25) { cancel.isEnabled })
        cancel.tap()
        XCTAssertTrue(cancel.gone(within: Self.actionTimeout))
        XCTAssertFalse(text(containing: "Link not opened yet").exists)
        XCTAssertTrue(element("guest-person-plotarmordev").exists, "cancelling an invite must not touch guests")
    }

    /// Cancel link takes both halves, the chat and the AI app part: neither stays listed.
    func testCancellingALinkEndsItInAIAppsToo() {
        launch("sharedaccess", pendingInvite: true, environment: ["HERDR_MOCK_SHARE_LINKS": "1"])
        openSharedAccess()
        let cancel = element("guest-cancel-sam")
        XCTAssertTrue(cancel.exists(within: Self.actionTimeout))
        XCTAssertTrue(poll(Self.actionTimeout, every: 0.25) { cancel.isEnabled })
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "guest-cancel-sam").count, 1,
                       "one link is one row")
        cancel.tap()
        XCTAssertTrue(cancel.gone(within: Self.actionTimeout))
        XCTAssertFalse(text(containing: "Link not opened").exists)
    }

    /// mcb-air is a saved machine with no agents, so nothing in the agent list names it. Its
    /// guest must still be listed, from its own daemon, and be revocable there.
    func testAGuestOnASavedMachineWithoutAgentsIsListedAndRevocable() {
        launch("sharedaccess", environment: ["HERDR_MOCK_SAVED_PEER_GUEST": "1"])
        openSharedAccess()
        let row = element("guest-person-sam")
        XCTAssertTrue(row.exists(within: Self.actionTimeout),
                      "a guest on an agent-less saved machine must be listed")
        XCTAssertTrue(text(containing: "notes on mcb-air").exists, "the row must name the machine that holds it")
        openPerson("sam")
        stopSharing("sam")
        XCTAssertTrue(element("guest-person-plotarmordev").exists(within: Self.actionTimeout), "only sam is revoked")
        XCTAssertFalse(row.exists)
    }

    /// Drags the open page down from `top`, a text near its top, until `shown` is there.
    private func pullToRefresh(from top: XCUIElement, until shown: XCUIElement) {
        for _ in 0..<3 where !shown.exists {
            let start = top.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            // On a tall iPad the short pull can show the spinner without triggering refresh.
            let distance = max(450, app.frame.height * 0.55)
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                        withVelocity: .default, thenHoldForDuration: 0.3)
            _ = shown.exists(within: 5)
        }
    }

    /// herdrup#1602: when `machine.status` fails, mcb-air (no agents) is not known, so Shared
    /// must say that a read failed, and pull to refresh must bring mcb-air's guest back.
    func testAFailedMachineListShowsInSharedAccessUntilAPullReadsItAgain() {
        launch("sharedaccess", environment: ["HERDR_MOCK_SAVED_PEER_GUEST": "1",
                                             "HERDR_MOCK_MACHINE_STATUS": "fail-once"])
        openSharedAccess()
        XCTAssertTrue(element("guest-person-plotarmordev").exists(within: Self.actionTimeout))
        let failure = text(containing: "Jerry's Mac Studio: transport_error: connection refused")
        XCTAssertTrue(failure.exists(within: Self.actionTimeout), "the failed machine list must be shown")
        let sam = element("guest-person-sam")
        XCTAssertFalse(sam.exists, "mcb-air is not known yet")
        shoot("owner-8-machines-failed")

        pullToRefresh(from: text(containing: "PEOPLE"), until: sam)
        XCTAssertTrue(sam.exists, "pull to refresh must read the machines again")
        XCTAssertTrue(failure.gone(within: Self.actionTimeout), "the note goes once the machines are read")
    }

    /// The same failure in Settings → Machines → Federation.
    func testAFailedMachineListShowsInFederationUntilAPullReadsItAgain() {
        launch("sharedaccess", environment: ["HERDR_MOCK_MACHINE_STATUS": "fail-once"])
        let card = element("settings-machine-card")
        XCTAssertTrue(card.exists(within: 20), "Settings should list the machine")
        card.tap()
        XCTAssertTrue(text(containing: "pi-burj").exists(within: Self.actionTimeout), "Machines did not open")
        let failure = text(containing: "Jerry's Mac Studio: transport_error: connection refused")
        XCTAssertTrue(failure.exists(within: Self.actionTimeout), "the failed machine list must be shown")
        let saved = text(containing: "mcb-air")
        XCTAssertFalse(saved.exists, "mcb-air is not known yet")
        shoot("owner-9-federation-failed")

        pullToRefresh(from: element("settings-machine-hero"), until: saved)
        XCTAssertTrue(saved.exists, "pull to refresh must read the machines again")
        XCTAssertTrue(failure.gone(within: Self.actionTimeout), "the note goes once the machines are read")
    }

    func testFailedMachineListIsNotAnEmptyDirectory() {
        launch("sharedaccess", environment: ["HERDR_MOCK_MACHINE_STATUS": "fail-once", "HERDR_MOCK_NO_PEERS": "1"])
        let card = element("settings-machine-card")
        XCTAssertTrue(card.exists(within: 20))
        card.tap()
        let failure = text(containing: "transport_error: connection refused")
        XCTAssertTrue(failure.exists(within: Self.actionTimeout))
        let empty = text(containing: "No saved machines yet.")
        XCTAssertFalse(empty.exists)
        shoot("federation-no-peers-failed")
        pullToRefresh(from: element("settings-machine-hero"), until: empty)
        XCTAssertTrue(empty.exists)
        XCTAssertTrue(failure.gone(within: Self.actionTimeout))
    }

    func testGuestPermissionErrorKeepsTheDirectoryFailure() {
        launch("sharedaccess", environment: ["HERDR_MOCK_MACHINE_STATUS": "fail-once",
                                             "HERDR_MOCK_GUEST_LIST_FORBIDDEN": "1"])
        openSharedAccess()
        XCTAssertTrue(text(containing: "Only the machine's owner can manage guests.").exists(within: Self.actionTimeout))
        XCTAssertTrue(text(containing: "transport_error: connection refused").exists(within: Self.actionTimeout))
        shoot("shared-access-directory-and-guest-failures")
    }

    func testUnknownMethodCodeAlsoMeansAnOlderHerdr() {
        launch("sharedaccess", environment: ["HERDR_MOCK_MACHINE_STATUS": "unknown-method"])
        openSharedAccess()
        XCTAssertTrue(element("guest-person-plotarmordev").exists(within: Self.actionTimeout))
        XCTAssertFalse(text(containing: "unknown_method").exists)
    }

    /// A herdr from before `machine.status` has no saved machines to name: that is no failure.
    func testAHerdrWithoutMachineStatusShowsNoFailure() {
        launch("sharedaccess", environment: ["HERDR_MOCK_MACHINE_STATUS": "unsupported"])
        openSharedAccess()
        XCTAssertTrue(element("guest-person-plotarmordev").exists(within: Self.actionTimeout))
        XCTAssertFalse(text(containing: "Jerry's Mac Studio: ").exists, "an older herdr is not a failure")
    }

    /// A failed guest.audit must read as a failure, not as a guest who did nothing, and must
    /// not hide the people and invites that did load.
    func testAFailedAuditSaysSoInsteadOfAnEmptyLog() {
        launch("sharedaccess", pendingInvite: true, environment: ["HERDR_MOCK_AUDIT_FAIL": "1"])
        openSharedAccess()
        let failure = element("guest-log-failure")
        XCTAssertTrue(failure.exists(within: Self.actionTimeout), "the audit failure must be shown")
        XCTAssertTrue(failure.label.contains("Couldn't load the activity log"))
        XCTAssertTrue(failure.label.contains("audit.jsonl is unreadable"), "the reason must be shown: \(failure.label)")
        XCTAssertFalse(text(containing: "No activity yet.").exists, "a failed log is not an empty one")
        XCTAssertTrue(element("guest-person-plotarmordev").exists, "people still load")
        XCTAssertTrue(element("guest-cancel-sam").exists, "invites still load")
        shoot("owner-7-audit-failed")
    }

    // MARK: Share Gram (herdrup#338)

    /// Taps a SwiftUI switch row on its switch (the right edge), until its value reads `on`.
    private func setSwitch(_ id: String, on: Bool) {
        let row = element(id)
        XCTAssertTrue(row.exists(within: Self.actionTimeout), "\(id) is missing")
        for _ in 0..<3 where !row.isHittableOnScreen { app.swipeUp() }
        let want = on ? "1" : "0"
        for _ in 0..<3 where (row.value as? String) != want {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            _ = poll(3, every: 0.25) { (row.value as? String) == want }
        }
        XCTAssertEqual(row.value as? String, want, "\(id) should be \(on ? "on" : "off")")
    }

    func testShareGramIsOffByDefaultAndGoesOutWithTheInvite() {
        launch("share")
        openShareSheet()
        typeGuestName("plotarmordev\n")
        let toggle = element("guest-share-gram")
        XCTAssertTrue(toggle.exists(within: Self.actionTimeout), "the sheet should offer Share Gram")
        XCTAssertEqual(toggle.value as? String, "0", "Gram is not shared unless the owner asks")
        setSwitch("guest-share-gram", on: true)
        shoot("guest-gram-owner-share-switch")
        element("guest-share-create").tap()
        let gram = element("guest-invite-gram")
        XCTAssertTrue(gram.exists(within: Self.actionTimeout), "the invite should state its Gram sharing")
        XCTAssertTrue(gram.label.contains("Shared") && !gram.label.contains("Not shared"),
                      "the daemon stored share_gram: \(gram.label)")
    }

    func testSharedAccessTurnsShareGramOnForAnExistingGuest() {
        launch("sharedaccess")
        openSharedAccess()
        openPerson("plotarmordev")
        XCTAssertEqual(element("guest-share-gram-llm-opt").value as? String, "0")
        setSwitch("guest-share-gram-llm-opt", on: true)
        XCTAssertTrue(text(containing: "on Jerry's Mac Studio · since").exists, "the agent row names the machine")
        XCTAssertTrue(text(containing: "· Gram shared").exists(within: Self.actionTimeout),
                      "the reloaded page shows the guest.update")
        shoot("guest-gram-owner-guest-toggle")
    }

    // MARK: Folder sharing (#1257)

    /// `HERDR_MOCK_FOLDER_SHARE=1`: the daemon shares folders, Research holds llm-opt and
    /// bench, and plotarmordev holds Research next to llm-opt.
    private static let folderShare = ["HERDR_MOCK_FOLDER_SHARE": "1"]

    /// Research's long-press offers Share folder…, whose sheet names the folder and the live
    /// agents the guest will see; the invite it creates grants the folder.
    func testFolderShareSheetNamesTheFolderAndItsAgents() {
        launch("sharedaccesshome", environment: Self.folderShare)
        // HERDR_MOCK_STILL keeps every agent idle, so Research sits in the shut Idle group.
        let idle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle")).firstMatch
        XCTAssertTrue(idle.waitForHittable(timeout: 20), "the home shows the Idle group")
        idle.tapToExpand()
        let folder = element("agent-folder-research")
        XCTAssertTrue(folder.waitForHittable(timeout: 10), "the home lists the Research folder")
        folder.press(forDuration: 1.0)
        let share = app.buttons["Share folder…"]
        XCTAssertTrue(share.waitForHittable(timeout: 5), "a folder's long-press offers Share folder…")
        share.tap()

        XCTAssertTrue(app.staticTexts["Share folder Research"].exists(within: Self.actionTimeout),
                      "the sheet names the folder")
        XCTAssertTrue(text(containing: "2 live agents in folder: llm-opt, bench").exists,
                      "the sheet lists the folder's live agents")
        XCTAssertTrue(element("guest-share-folder-summary").exists)
        shoot("guest-folder-owner-share-sheet")

        typeGuestName("sam\n")
        element("guest-share-create").tap()
        XCTAssertTrue(element("guest-invite-qr").exists(within: Self.actionTimeout),
                      "the daemon took the folder invite")
        // UI tests launch with animations off (UITestMotion), so the invite's fade is instant:
        // once Send… is hittable the invite is on screen.
        XCTAssertTrue(element("guest-invite-send").waitForHittable(timeout: 5), "Send… is live")
        shoot("guest-folder-owner-invite")
    }

    /// One person holding a folder and an agent: both are under CHAT, and the folder row lists
    /// its live agents, with its own Remove.
    func testPersonPageListsAFolderNextToAnAgent() {
        launch("sharedaccess", environment: Self.folderShare)
        openSharedAccess()
        openPerson("plotarmordev")
        XCTAssertTrue(text(containing: "CHAT").exists(within: Self.actionTimeout),
                      "a folder and an agent share one section")
        let folder = element("guest-agent-Research")
        XCTAssertTrue(folder.exists, "the folder grant is listed")
        XCTAssertTrue(folder.label.contains("2 agents: llm-opt, bench"), "the row lists Research's agents: \(folder.label)")
        XCTAssertTrue(element("guest-agent-llm-opt").exists, "the agent grant is listed beside it")
        XCTAssertTrue(element("guest-agent-remove-Research").exists, "the folder can be removed on its own")
        shoot("guest-folder-owner-person")
    }

    // MARK: People with a HerdrUp account (account-linked shares, frames o1-o3)

    /// The account-shares design's people (`HERDR_MOCK_ACCOUNT_PEOPLE=1`): Nike holds llm-opt
    /// and orgstudio on her HerdrUp account (iPhone, MacBook, a browser), sam a plain share on
    /// one iPhone.
    private func openAccountPeople(_ environment: [String: String] = [:]) {
        launch("sharedaccess", environment: environment.merging(["HERDR_MOCK_ACCOUNT_PEOPLE": "1"]) { _, new in new })
        openSharedAccess()
    }

    /// A design comparison shot, kept as `iphone-`/`ipad-` + `name` (as TopicsDesignShotsTests).
    private func designShot(_ name: String) {
        attach(app.screenshot(), (UIDevice.current.userInterfaceIdiom == .pad ? "ipad-" : "iphone-") + name)
    }

    private func reveal(_ element: XCUIElement) {
        for _ in 0..<4 where !element.isHittableOnScreen { app.swipeUp() }
    }

    /// o1: one row per person. Nike's two shares are one row naming both agents and every
    /// device; sam's plain share says it is one device; the log has Nike's added device.
    func testPeopleListOneRowPerPersonWithTheirDevices() {
        openAccountPeople()
        let nike = element("guest-person-Nike")
        XCTAssertTrue(nike.exists(within: Self.actionTimeout))
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "guest-person-Nike").count, 1,
                       "two shares of one account are one person")
        XCTAssertTrue(nike.label.contains("llm-opt, orgstudio on Jerry's Mac Studio"), nike.label)
        XCTAssertTrue(nike.label.contains("HerdrUp account · iPhone, MacBook, Browser (Chrome on macOS)"), nike.label)
        XCTAssertTrue(nike.label.contains("active"), nike.label)

        let sam = element("guest-person-sam")
        XCTAssertTrue(sam.exists)
        XCTAssertTrue(sam.label.contains("llm-opt on Jerry's Mac Studio"), sam.label)
        XCTAssertTrue(sam.label.contains("Only this device · iPhone"), sam.label)
        XCTAssertTrue(text(containing: "2 people · 2 agents").exists, "the header counts people, not shares")

        let added = text(containing: "Nike added a device")
        XCTAssertTrue(added.exists, "the activity log shows the added device")
        XCTAssertTrue(added.label.contains("Browser (Chrome on macOS)"), added.label)
        designShot("shares-o1-people")
    }

    /// o2: Nike's page lists both agents and all three devices; ⋯ → Remove device takes the
    /// MacBook off every share it may use.
    func testPersonPageListsAgentsAndDevicesAndRemovesADevice() {
        openAccountPeople()
        openPerson("Nike")
        let header = element("guest-person-header")
        XCTAssertTrue(header.label.contains("HerdrUp account · 3 devices"), header.label)
        XCTAssertTrue(header.label.contains("Active now on iPhone"), header.label)
        for agent in ["llm-opt", "orgstudio"] {
            XCTAssertTrue(element("guest-agent-\(agent)").exists, "\(agent) is listed")
            XCTAssertTrue(element("guest-agent-remove-\(agent)").exists, "\(agent) has its own Remove")
        }
        for device in ["iPhone", "MacBook", "Browser (Chrome on macOS)"] {
            XCTAssertTrue(element("guest-device-\(device)").exists, "\(device) is listed")
            XCTAssertTrue(element("guest-device-menu-\(device)").exists, "\(device) has its ⋯")
        }
        XCTAssertTrue(element("guest-device-iPhone").label.contains("active now"))
        XCTAssertFalse(text(containing: "notification").exists, "a new device sends the owner no push")
        XCTAssertTrue(element("guest-person-remove").exists)
        designShot("shares-o2-person")

        let menu = element("guest-device-menu-MacBook")
        reveal(menu)
        menu.tap()
        let remove = app.buttons["Remove device"].firstMatch
        XCTAssertTrue(remove.exists(within: Self.actionTimeout), "⋯ offers Remove device")
        remove.tap()
        let confirm = element("guest-confirm-remove-device")
        XCTAssertTrue(confirm.exists(within: Self.actionTimeout), "removing a device asks first")
        confirm.tap()
        XCTAssertTrue(element("guest-device-MacBook").gone(within: Self.actionTimeout), "the MacBook is removed")
        XCTAssertTrue(element("guest-device-iPhone").exists && element("guest-device-Browser (Chrome on macOS)").exists,
                      "the other devices keep the share")
        XCTAssertTrue(header.label.contains("HerdrUp account · 2 devices"), header.label)
    }

    /// iPad with the sidebar hidden: the round Show sidebar button must not cover the person
    /// page's Back (#1116 post-merge P1), whose bar is a `SectionTopBar`, not the pane header.
    /// Through the home shell (`sharedaccesshome`): Settings alone has no sidebar to hide. A
    /// portrait iPad floats the sidebar and choosing Shared put it away; a wide
    /// landscape window stands it beside the page until Hide sidebar.
    func testHiddenSidebarLeavesThePersonPagesBackReachable() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("the floating sidebar and its Show sidebar button are iPad-only")
        }
        launch("sharedaccesshome", environment: ["HERDR_MOCK_ACCOUNT_PEOPLE": "1"])
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForHittable(timeout: 20), "the sidebar offers Settings")
        settings.tap()
        let sharedAccess = app.staticTexts["Shared"].firstMatch
        XCTAssertTrue(sharedAccess.waitForHittable(timeout: Self.actionTimeout), "Settings should list Shared")
        sharedAccess.tap()
        XCTAssertTrue(app.sidebarScrim.gone(within: Self.actionTimeout), "choosing a page puts a floating sidebar away")
        let floating = app.sidebarToggle("Hide sidebar") == nil
        openPerson("Nike")
        let hide = app.buttons["Hide sidebar"].firstMatch
        if !floating {
            XCTAssertTrue(hide.waitForHittable(timeout: Self.actionTimeout), "the sidebar offers Hide sidebar")
            hide.tap()
        }
        let show = app.buttons["Show sidebar"].firstMatch
        let back = element("guest-person-back")
        XCTAssertTrue(show.waitForHittable(timeout: Self.actionTimeout), "Show sidebar appears once the sidebar is hidden")
        XCTAssertTrue(back.waitForHittable(timeout: Self.actionTimeout), "Back stays on screen")
        let showFrame = show.frame, backFrame = back.frame
        designShot("shares-o2-person-sidebar-hidden")
        // The hidden state is remembered across launches: bring the sidebar back first.
        show.tap()
        // Not `waitForHittable`: XCTest can call the restored Hide button not hittable, for 30 s
        // while the app is idle, though it works: AgentListChromeTests
        // .testTabletSidebarCanHideAndRestoreInEverySection taps it.
        XCTAssertTrue(poll(Self.actionTimeout, every: 0.1) { app.sidebarToggle("Hide sidebar") != nil },
                      "Show sidebar brings the sidebar back")
        if floating { app.dismissOverlaySidebar() }
        XCTAssertFalse(showFrame.intersects(backFrame), "Show sidebar \(showFrame) covers Back \(backFrame)")
    }

    /// An agent's Remove ends that one share only, and its confirmation names the devices
    /// that share reaches: the browser never opened orgstudio.
    func testRemovingOneAgentKeepsTheOther() {
        openAccountPeople()
        openPerson("Nike")
        let remove = element("guest-agent-remove-orgstudio")
        XCTAssertTrue(remove.exists)
        remove.tap()
        let confirm = app.alerts.buttons["Remove orgstudio"].firstMatch
        XCTAssertTrue(confirm.exists(within: Self.actionTimeout), "removing an agent asks first")
        XCTAssertTrue(text(containing: "Nike loses orgstudio on Jerry's Mac Studio on all 2 devices (MacBook, iPhone)").exists,
                      "the confirmation names orgstudio's own devices")
        confirm.tap()
        XCTAssertTrue(element("guest-agent-orgstudio").gone(within: Self.actionTimeout))
        XCTAssertTrue(element("guest-agent-llm-opt").exists, "Nike keeps llm-opt")
    }

    /// A reload that fails after an action says nothing about who has access: the page stays
    /// with the action's error and says it may be out of date, instead of closing as if Nike
    /// were gone.
    func testAFailedReloadKeepsThePersonPageAndItsError() {
        openAccountPeople(["HERDR_MOCK_GOES_DOWN": "1"])
        openPerson("Nike")
        element("guest-agent-remove-orgstudio").tap()
        let confirm = app.alerts.buttons["Remove orgstudio"].firstMatch
        XCTAssertTrue(confirm.exists(within: Self.actionTimeout))
        confirm.tap()
        let ok = app.alerts.buttons["OK"].firstMatch
        XCTAssertTrue(ok.exists(within: Self.actionTimeout), "the failed removal says so")
        XCTAssertTrue(text(containing: "connection refused").exists)
        ok.tap()
        XCTAssertTrue(element("guest-person-stale").exists(within: Self.actionTimeout),
                      "the page stays and says it may be out of date")
        XCTAssertTrue(element("guest-person-header").exists)
        XCTAssertTrue(element("guest-agent-orgstudio").exists, "nothing says orgstudio went")
    }

    /// o3: Stop sharing asks first, naming the agents, the machine and every device, then
    /// revokes the person: the page closes and her row is gone, sam's stays.
    func testRemovingAPersonAsksThenRemovesEveryShare() {
        openAccountPeople()
        openPerson("Nike")
        let confirm = openStopSheet("Nike")
        let chat = element("guest-stop-row")
        XCTAssertTrue(chat.label.contains("llm-opt, orgstudio on Jerry's Mac Studio"), chat.label)
        XCTAssertTrue(chat.label.contains("iPhone, MacBook, Browser (Chrome on macOS)"), chat.label)
        XCTAssertTrue(element("guest-stop-cancel").exists)
        designShot("shares-o3-confirm")
        reveal(confirm)
        confirm.tap()

        XCTAssertTrue(element("guest-person-header").gone(within: Self.actionTimeout), "the page closes once Nike is gone")
        XCTAssertTrue(element("guest-person-sam").exists(within: Self.actionTimeout), "sam keeps his share")
        XCTAssertFalse(element("guest-person-Nike").exists, "Nike's row is gone")
        XCTAssertTrue(text(containing: "Access revoked").exists(within: Self.actionTimeout),
                      "the revoke shows in the activity log")
    }

    // MARK: AI apps

    /// Nike's AI app is on her row and page. Stop sharing lists it with the chat; when it can't
    /// be ended the sheet says so and stays, and trying again ends the rest.
    func testStoppingReportsAnAIAppThatCouldNotBeEndedAndTriesAgain() {
        openAccountPeople(["HERDR_MOCK_SHARE_LINKS": "stop-fails-once"])
        let nike = element("guest-person-Nike")
        XCTAssertTrue(nike.exists(within: Self.actionTimeout))
        XCTAssertTrue(poll(Self.actionTimeout, every: 0.25) {
            nike.label.contains("AI app (Claude) · llm-opt on Jerry's Mac Studio")
        }, nike.label)
        designShot("shared-ai-apps")
        openPerson("Nike")
        XCTAssertTrue(element("guest-app-Claude").exists(within: Self.actionTimeout), "the page lists the AI app")
        XCTAssertTrue(element("guest-app-remove-Claude").exists, "the AI app has its own Remove")
        designShot("shared-person-ai-app")

        let confirm = openStopSheet("Nike")
        XCTAssertTrue(text(containing: "AI app (Claude)").exists)
        reveal(confirm)
        confirm.tap()
        XCTAssertTrue(text(containing: "Couldn't stop AI app (Claude)").exists(within: Self.actionTimeout),
                      "the part that could not be ended is named")
        designShot("shared-stop-failed")
        reveal(confirm)
        confirm.tap()
        XCTAssertTrue(confirm.gone(within: Self.actionTimeout), "the second try ends it")
        XCTAssertTrue(element("guest-person-sam").exists(within: Self.actionTimeout), "sam keeps his share")
        XCTAssertFalse(element("guest-person-Nike").exists)
    }

    /// An AI app that only has sam's name may be the owner's own: it ends only when ticked.
    func testAnAIAppThatMayBeTheOwnersIsPickedDeliberately() {
        openAccountPeople(["HERDR_MOCK_SHARE_LINKS": "1"])
        openPerson("sam")
        XCTAssertTrue(element("guest-app-ChatGPT").exists(within: Self.actionTimeout))
        let confirm = openStopSheet("sam")
        let app = element("guest-stop-app-ChatGPT")
        XCTAssertTrue(app.label.contains("May be your own app"), app.label)
        XCTAssertTrue(poll(Self.actionTimeout, every: 0.25) { app.label.contains("llm-opt") },
                      "the sheet names the agents the app can use now: \(app.label)")
        XCTAssertEqual(app.value as? String, "unselected")
        app.tap()
        XCTAssertTrue(poll(Self.actionTimeout, every: 0.25) { app.value as? String == "selected" })
        designShot("shared-stop-untied")
        reveal(confirm)
        confirm.tap()
        XCTAssertTrue(confirm.gone(within: Self.actionTimeout))
        XCTAssertTrue(element("guest-person-Nike").exists(within: Self.actionTimeout))
        XCTAssertFalse(element("guest-person-sam").exists)
    }
}
