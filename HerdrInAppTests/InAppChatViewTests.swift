import Hammer
import UIKit
import XCTest
@testable import Herdr

/// In-process Hammer versions of selected `HerdrUITests/ChatViewTests` cases (`iphone-app`).
@MainActor
final class InAppChatViewTests: InAppTestCase {

    private func launchChat(_ environment: [String: String] = [:], still: Bool = true) async throws {
        var env = environment
        if still { env["HERDR_MOCK_STILL"] = "1" }
        try await launch(mock: "chatview", environment: env)
    }

    private func openAgent(_ name: String) async throws {
        let row = await waitForLabel(name, timeout: 12)
        assertFound(row, "the home should list \(name)")
        if let row { try await tap(row) }
    }

    private func chatTurns() -> Int {
        guard let chat = node(id: "chat-view") else { return -1 }
        return Int((chat.value ?? "").replacingOccurrences(of: "turns=", with: "")) ?? -1
    }

    /// In-process version of `HerdrUITests/ChatViewTests/testOmpAgentOpensInChatAndSwitches`.
    func testOmpAgentOpensInChatAndSwitches() async throws {
        try await launchChat()
        try await openAgent("herdr-app")

        assertFound(await waitForID("chat-view", timeout: 10), "an omp agent should open in Chat")
        let chatSwitch = try XCTUnwrap(button(id: "chat-switch-chat"))
        XCTAssertTrue(chatSwitch.traits.contains(.selected), "Chat should be the selected segment")
        assertFound(await waitForID("chat-ask", timeout: 8), "the pending question should show as a card")

        let terminalSwitch = try XCTUnwrap(button(id: "chat-switch-terminal"))
        try await tap(terminalSwitch)
        assertHolds(await waitUntilGone(id: "chat-view", timeout: 6), "Terminal should hide the chat")
        XCTAssertTrue(button(id: "chat-switch-terminal")?.traits.contains(.selected) == true)

        try await tap(try XCTUnwrap(button(id: "chat-switch-chat")))
        assertFound(await waitForID("chat-view", timeout: 6), "Chat should come back")
    }

    /// In-process version of `HerdrUITests/ChatViewTests/testScrollingUpLoadsOlderTurns`.
    func testScrollingUpLoadsOlderTurns() async throws {
        try await launchChat()
        try await openAgent("herdr-app")

        let chat = try require(await waitForID("chat-view", timeout: 10))
        assertHolds(await waitUntilTrue(timeout: 8) { self.chatTurns() > 0 }, "the newest page should load")
        let first = chatTurns()

        var loaded = false
        for _ in 0..<12 where !loaded {
            try await hammer.fingerSwipe(at: chat.frame, direction: .down, distance: 350, duration: 0.15)
            loaded = await waitUntilTrue(timeout: 2) { self.chatTurns() > first }
        }
        XCTAssertTrue(loaded, "scrolling to the top should load an older page (had \(first) turns)")
    }

    /// In-process version of `HerdrUITests/ChatViewTests/testUpArrowJumpsToMyPreviousMessageAcrossAnOlderPage`.
    func testUpArrowJumpsToMyPreviousMessageAcrossAnOlderPage() async throws {
        try await launchChat(["HERDR_MOCK_CHAT_ORIGINS": "some"])
        try await openAgent("herdr-app")

        assertFound(await waitForID("chat-view", timeout: 10))
        assertHolds(await waitUntilTrue(timeout: 8) { self.chatTurns() > 0 }, "the newest page should load")
        let first = chatTurns()
        let up = try require(await waitForID("chat-jump-previous-mine", timeout: 8),
                               "an owner turn is above (or older pages remain)")

        let targetText = "Synthetic question 37: is check 37 green?"
        let skipped = [
            "Synthetic question 40: is check 40 green?",
            "Synthetic question 39: is check 39 green?",
            "Synthetic question 38: is check 38 green?",
            "Is the herdr fork's CI running again?",
        ]

        func visibleTop() -> CGFloat {
            guard let chat = node(id: "chat-view") else { return 0 }
            if let edge = node(id: "pane-header-edge") {
                return max(chat.frame.minY, edge.frame.maxY)
            }
            return chat.frame.minY
        }

        func onScreen(_ text: String) -> ElementSnapshot? {
            guard let chat = node(id: "chat-view"),
                  let item = node(label: text),
                  !item.frame.isEmpty,
                  chat.frame.contains(CGPoint(x: item.frame.midX, y: item.frame.minY + 1)),
                  item.frame.minY >= visibleTop() - 1
            else { return nil }
            return item
        }

        var landed = false
        for _ in 0..<2 where !landed {
            try await tap(node(id: "chat-jump-previous-mine") ?? up)
            landed = await waitUntilTrue(timeout: 8) { onScreen(targetText) != nil }
        }
        XCTAssertTrue(landed, "the up arrow should reach question 37, past the other and guest turns")
        XCTAssertGreaterThan(chatTurns(), first, "question 37 is on an older page, which the tap loaded")
        let chatFrame = try XCTUnwrap(node(id: "chat-view")?.frame)
        let target = try XCTUnwrap(node(label: targetText))
        XCTAssertGreaterThanOrEqual(target.frame.minY, visibleTop() - 1,
                                    "the jump puts the owner's message below the header, not under it")
        XCTAssertLessThan(target.frame.minY - visibleTop(), chatFrame.height / 3,
                          "the jump puts the owner's message at the top of the chat")
        for text in skipped {
            if let element = onScreen(text) {
                XCTAssertGreaterThanOrEqual(abs(element.frame.minY - target.frame.minY), 1,
                                            "never a jump to \(text)")
            }
        }
        assertFound(await waitForID("chat-jump-latest", timeout: 4), "the down arrow comes back")
    }

    /// In-process version of `HerdrUITests/ChatViewTests/testUpArrowAfterSearchStartsFromWhatIsOnScreen`.
    func testUpArrowAfterSearchStartsFromWhatIsOnScreen() async throws {
        try await launchChat()
        try await openAgent("herdr-app")

        assertFound(await waitForID("chat-view", timeout: 10))
        assertHolds(await waitUntilTrue(timeout: 8) { self.chatTurns() > 0 }, "the newest page should load")
        assertFound(await waitForID("chat-jump-previous-mine", timeout: 8))

        func atTop(_ text: String) -> Bool {
            guard let chat = node(id: "chat-view"),
                  let item = node(label: text),
                  !item.frame.isEmpty
            else { return false }
            return item.frame.minY >= chat.frame.minY - 1
                && item.frame.minY - chat.frame.minY < chat.frame.height / 3
        }

        let q38 = "Synthetic question 38: is check 38 green?"
        var reached = false
        for _ in 0..<6 where !reached {
            if let up = button(id: "chat-jump-previous-mine") { try await tap(up) }
            reached = await waitUntilTrue(timeout: 3) { atTop(q38) }
        }
        XCTAssertTrue(reached, "the up arrow should step up to question 38 on the newest page")
        let loaded = chatTurns()

        try await tap(try XCTUnwrap(button(id: "terminal-find")))
        let field = try require(await waitForID("terminal-find-field", timeout: 5))
        try await tap(field)
        try await type("CI running again")
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(id: "terminal-find-count")?.label == "1/1" })
        try await tap(try XCTUnwrap(button(id: "terminal-find")))
        assertHolds(await waitUntilTrue(timeout: 5) { !atTop(q38) }, "search moved the chat away from question 38")

        let up = try require(await waitForID("chat-jump-previous-mine", timeout: 5))
        try await tap(up)
        let landed = await waitUntilTrue(timeout: 6) {
            atTop("Synthetic question 40: is check 40 green?")
                || atTop("Synthetic question 39: is check 39 green?")
        }
        XCTAssertTrue(landed, "the tap should land on the owner's message just above the screen")
        XCTAssertEqual(chatTurns(), loaded, "no older page: question 37 was never the target")
    }

    /// Find showed a match at the bottom of the chat and was closed there: the next reply still
    /// scrolls into view (#520).
    /// No UI original: it needs the app's insides.
    func testAChatAtItsBottomKeepsFollowingAfterSearchCloses() async throws {
        try await launchChat(["HERDR_MOCK_CHAT_ANSWERED": "Merge"], still: false)
        try await openAgent("herdr-app")

        assertFound(await waitForID("chat-view", timeout: 10))
        assertHolds(await waitUntilTrue(timeout: 8) { self.chatTurns() > 0 }, "the newest page should load")

        try await tap(try require(await waitForID("terminal-find", timeout: 5)))
        try await tap(try require(await waitForID("terminal-find-field", timeout: 5)))
        try await type("updating the servers")
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(id: "terminal-find-count")?.label == "1/1" })
        try await tap(try XCTUnwrap(button(id: "terminal-find")))
        assertHolds(await waitUntilGone(id: "terminal-find-field", timeout: 5))
        assertHolds(await waitUntilGone(id: "chat-jump-latest", timeout: 5),
                    "the match is in the newest message, so the chat is still at its bottom")
        _ = await waitUntilTrue(timeout: 1) { false }

        let turns = chatTurns()
        ChatMockConversation.owner.grow()
        assertHolds(await waitUntilTrue(timeout: 15) { self.chatTurns() > turns }, "the next refresh brings the new turn")
        _ = await waitUntilTrue(timeout: 2) { false }
        XCTAssertNil(node(id: "chat-jump-latest"), "the new turn should scroll into view by itself")
    }

    /// A run so long that whole older pages hold only its steps: those pages change no row, and
    /// loading goes on by itself to the turns before the run.
    /// No UI original: it needs the app's insides.
    func testLoadingEarlierMessagesGoesOnPastALongRun() async throws {
        try await launchChat(["HERDR_MOCK_CHAT_LONG_RUN": "1"])
        try await openAgent("herdr-app")

        let chat = try require(await waitForID("chat-view", timeout: 10))
        // The newest page is five turns.
        assertHolds(await waitUntilTrue(timeout: 8) { (1...5).contains(self.chatTurns()) }, "the newest page should load")

        var atTop = false
        for _ in 0..<12 where !atTop {
            try await hammer.fingerSwipe(at: chat.frame, direction: .down, distance: 350, duration: 0.15)
            atTop = await waitUntilTrue(timeout: 1) {
                self.node(id: "chat-older-loading")?.isVisible == true || self.chatTurns() > 5
            }
        }
        XCTAssertTrue(atTop, "scrolling up should reach the top of what is loaded")
        assertHolds(await waitUntilTrue(timeout: 10) { self.chatTurns() > 5 },
                    "the turns before the run should load without another scroll")
    }

    /// The connection drops while a sent picture's preview loads: once it is back the picture
    /// shows, not the plain file box.
    /// No UI original: it needs the app's insides.
    func testASentPictureShowsOnceTheConnectionIsBack() async throws {
        GramView.Downloads.invalidate()
        try await launchChat(["HERDR_MOCK_CHAT_ATTACHMENTS": "1", "HERDR_MOCK_CHAT_ATTACHMENTS_DROP": "1"])
        try await openAgent("herdr-app")

        let chat = try require(await waitForID("chat-view", timeout: 10))
        assertHolds(await waitUntilTrue(timeout: 8) { self.chatTurns() > 0 }, "the newest page should load")
        // The sent files of the message with one picture: as wide as that picture's tile.
        let files = "chat-attachment-bundle-att1u"
        for _ in 0..<12 where node(id: files)?.isVisible != true {
            try await hammer.fingerSwipe(at: chat.frame, direction: .down, distance: 200, duration: 0.3)
            // At rest before the next look: swipes on a moving chat add up and fly past the picture.
            for _ in 0..<30 {
                let before = allNodes().map(\.frame)
                try await Task.sleep(for: .milliseconds(100))
                if allNodes().map(\.frame) == before { break }
            }
        }
        assertFound(node { $0.identifier == files && $0.isVisible }, "the message with one picture should be on screen")

        assertHolds(await waitUntilTrue(timeout: 10) {
            ChatAttachmentThumbnailCache.image(for: "gram-att-single") != nil
        }, "the picture should load once the connection is back")
        assertHolds(await waitUntilTrue(timeout: 3) {
            guard let tile = self.node(id: files) else { return false }
            return abs(tile.frame.width - tile.frame.height) < 1
        }, "the square picture should replace the wide file box")
    }

    /// Midnight passes with the chat open: today's messages become yesterday's (#537).
    /// No UI original: it needs the app's insides.
    func testDayLabelsMoveOnAtMidnight() async throws {
        try await launchChat()
        try await openAgent("herdr-app")

        let chat = try require(await waitForID("chat-view", timeout: 10))
        func dayLabel(_ day: String) -> ElementSnapshot? {
            node { $0.identifier == "chat-day" && $0.isVisible && $0.label?.hasPrefix(day) == true }
        }
        assertHolds(await waitUntilTrue(timeout: 8) { self.chatTurns() > 0 }, "the newest page should load")
        for _ in 0..<6 where dayLabel("Today") == nil {
            try await hammer.fingerSwipe(at: chat.frame, direction: .down, distance: 200, duration: 0.3)
        }
        XCTAssertNotNil(dayLabel("Today"), "the newest messages are from today")

        MockClock.ahead = 24 * 60 * 60
        defer { MockClock.ahead = 0 }
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
        assertHolds(await waitUntilTrue(timeout: 3) { dayLabel("Today") == nil && dayLabel("Yesterday") != nil },
                    "after midnight the same messages are from yesterday")
    }

    /// In-process version of `HerdrUITests/ChatViewTests/testToolsPanelStaysOpenPerAgentAcrossAgentSwitch`.
    func testToolsPanelStaysOpenPerAgentAcrossAgentSwitch() async throws {
        try await launchChat(still: false)
        try await openAgent("herdr-app")
        assertFound(await waitForID("chat-view", timeout: 10))

        let toggle = try require(await waitForID("chat-tools-toggle", timeout: 8))
        try await tap(toggle)
        assertFound(await waitForID("chat-tools-panel", timeout: 5), "the tools panel should open")

        if !hasSidebar {
            // The phone sheet covers Back until its dismissal finishes.
            let close = await waitForNode(timeout: 5) { $0.identifier == "chat-tools-close" && $0.isHittable }
            try await tap(try require(close))
            assertHolds(await waitUntilGone(id: "chat-tools-panel", timeout: 5))
            let back = await waitForNode(timeout: 5) { $0.label == "Back" && $0.traits.contains(.button) && $0.isHittable }
            try await tap(try require(back))
        }
        try await openAgent("keephair")
        assertFound(await waitForID("terminal-surface", timeout: 10), "keephair should open")
        assertHolds(await waitUntilGone(id: "chat-tools-panel", timeout: 5),
                      "another agent has its own (closed) panel")

        if !hasSidebar {
            try await tap(try XCTUnwrap(button(label: "Back")))
        }
        try await openAgent("herdr-app")
        assertFound(await waitForID("chat-view", timeout: 10))
        if hasSidebar {
            assertFound(await waitForID("chat-tools-panel", timeout: 5),
                            "herdr-app's tools panel should still be open")
        } else {
            assertHolds(await waitUntilGone(id: "chat-tools-panel", timeout: 5),
                          "on phone width, returning must not open a covering tools panel")
        }
    }
}
