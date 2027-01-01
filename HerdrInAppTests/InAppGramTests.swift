import Hammer
import UIKit
import XCTest
@testable import Herdr

/// In-process Hammer versions of selected `HerdrUITests/GramTests` cases (`iphone-terminal`).
@MainActor
final class InAppGramTests: InAppTestCase {

    private func resultObject(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    /// No UI original: it needs the app's insides.
    func testMockGramUnreadPagesAfterRepeatedMark() async throws {
        try await launch(mock: "list")
        let fixture = try XCTUnwrap(try resultObject(MockWireFixtures.gramList)["result"] as? [String: Any])
        let data = try JSONSerialization.data(withJSONObject: ["gram.list": fixture])
        let served = try XCTUnwrap(DesktopReferenceMock.Served(String(decoding: data, as: UTF8.self)))
        let desktop = DesktopReferenceMockTransport(served: served)
        let app = MockTransport()
        let paths: [(String) async throws -> String] = [app.roundTrip, desktop.roundTrip]
        let cases = [
            (#"{"unread_only":true,"limit":1}"#, ["g3"], true),
            (#"{ "limit" : 1, "unread_only" : true }"#, ["g3"], true),
            (#"{"unread_only":true,"limit":2}"#, ["g3", "g4"], false),
            (#"{"unread_only":true}"#, ["g3", "g4"], false),
        ]
        for answer in paths {
            for _ in 0..<2 {
                _ = try await answer(#"{"method":"gram.mark_read","params":{"id":"g2"}}"#)
            }
            for (params, ids, hasMore) in cases {
                let json = try await answer(#"{"method":"gram.list","params":\#(params)}"#)
                let result = try XCTUnwrap(try resultObject(json)["result"] as? [String: Any])
                let rows = try XCTUnwrap(result["messages"] as? [[String: Any]])
                XCTAssertEqual(rows.compactMap { $0["id"] as? String }, ids, params)
                XCTAssertEqual(result["unread_count"] as? Int, 2, params)
                XCTAssertEqual(result["has_more"] as? Bool, hasMore, params)
            }
            let json = try await answer(#"{"method":"gram.list","params":{"limit":0}}"#)
            let error = try XCTUnwrap(try resultObject(json)["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? String, "invalid_params")
        }
    }

    /// No UI original: it needs the app's insides.
    func testMockGramHeadAndForkProbeClassification() {
        let cases: [([String: Any], Bool, Bool)] = [
            ([:], true, false),
            (["limit": 1], true, true),
            (["limit": 1, "unread_only": false], true, true),
            (["limit": 1, "unread_only": false, "only_queue": false], true, true),
            (["limit": 1, "only_queue": true], true, false),
            (["limit": 1, "if_unchanged_digest": "abc"], true, false),
            (["limit": 1, "caller_pane_id": "pane"], true, false),
            (["limit": 1, "unread_only": true], false, false),
            (["limit": 1, "before_id": "g9"], false, false),
        ]
        for (params, head, fork) in cases {
            let query = MockGramListQuery(params)
            XCTAssertEqual(query.isHeadPoll, head)
            XCTAssertEqual(query.isForkProbe, fork)
        }
    }

    /// No UI original: it needs the app's insides.
    func testMockGramLimitCapAndUnboundedDefault() async throws {
        let messages: [[String: Any]] = (0..<501).map {
            ["id": String($0), "direction": "agent_to_owner", "read_by_owner": false]
        }
        let fixture = ["messages": messages]
        let servedData = try JSONSerialization.data(withJSONObject: ["gram.list": fixture])
        let served = try XCTUnwrap(DesktopReferenceMock.Served(String(decoding: servedData, as: UTF8.self)))
        let desktop = DesktopReferenceMockTransport(served: served)
        let appData = try JSONSerialization.data(withJSONObject: ["result": fixture])
        let list = String(decoding: appData, as: UTF8.self)
        for (limit, count) in [(nil as Int?, 501), (999, 500)] {
            var params: [String: Any] = ["unread_only": true]
            if let limit { params["limit"] = limit }
            let request = try JSONSerialization.data(withJSONObject: ["method": "gram.list", "params": params])
            let desktopPage = try await desktop.roundTrip(String(decoding: request, as: UTF8.self))
            let appPage = MockTransport.applyingOwnerReads([], to: list, query: MockGramListQuery(params))
            for json in [desktopPage, appPage] {
                let result = try XCTUnwrap(try resultObject(json)["result"] as? [String: Any])
                XCTAssertEqual((result["messages"] as? [[String: Any]])?.count, count)
                XCTAssertEqual(result["unread_count"] as? Int, 501)
                XCTAssertEqual(result["has_more"] as? Bool, count < 501)
            }
        }
    }

    private func launchGram(environment: [String: String] = [:]) async throws {
        try await launch(mock: "list", environment: environment)
        let tab = try require(await waitForLabel("Gram", traits: .button, timeout: 10))
        try await tap(tab)
    }

    private func openSearchField() async throws -> ElementSnapshot {
        if hasSidebar {
            let field = try require(await waitForID("gram-search-field", timeout: 5),
                                      "the sidebar should hold the Gram search")
            XCTAssertNil(button(id: "gram-search"),
                         "with the sidebar's field the page shows no search toggle of its own")
            return field
        }
        let toggle = try require(await waitForID("gram-search", timeout: 5),
                                   "the header should offer search")
        XCTAssertTrue(toggle.isHittable, "the newest message must not cover the search control")
        try await tap(toggle)
        return try require(await waitForID("gram-search-field", timeout: 5),
                             "the search button should reveal the search field")
    }

    private func assertOpensAtTheUnreadRule(count: Int, file: StaticString = #filePath,
                                            line: UInt = #line) async {
        let rule = await waitForID("gram-unread-rule", timeout: 10)
        XCTAssertNotNil(rule, "the unread rule should draw", file: file, line: line)
        assertFound(await waitForID("gram-header-pill", timeout: 5),
                        "the floating header shows the Gram pill", file: file, line: line)
        XCTAssertEqual(rule?.label, "\(count) unread", file: file, line: line)
        let landed = await waitUntilTrue(timeout: 5) {
            guard let r = self.node(id: "gram-unread-rule"),
                  let header = self.node(id: "gram-header-pill"),
                  let feed = self.node(id: "gram-feed")
            else { return false }
            return r.isHittable && r.frame.minY >= header.frame.maxY && r.frame.maxY <= feed.frame.maxY
        }
        XCTAssertTrue(landed, "the feed should open with the unread rule on screen below the header",
                      file: file, line: line)
    }

    private func waitForMessageCount(_ count: Int, timeout: TimeInterval = 5) async -> Bool {
        let expected = "\(count) messages"
        return await waitUntilTrue(timeout: timeout) {
            self.node(id: "gram-feed-messages")?.value == expected
        }
    }

    private func waitForPlaceRestored(at anchorID: String) async {
        // A failed restore ends as "unsettled <id>".
        let settled = await waitUntilTrue(timeout: 10) {
            self.node(id: "gram-feed-anchor")?.label == "settled \(anchorID)"
        }
        XCTAssertTrue(settled, "the feed's place restore should land on \(anchorID); "
            + "it says \(node(id: "gram-feed-anchor")?.label ?? "nothing")")
    }

    private func rowRenders() throws -> Int {
        let probe = try require(node(id: "gram-row-renders"), "the DEBUG row-render probe should be present")
        return try require(probe.label.flatMap { Int($0) }, "the row-render probe should hold a number")
    }

    private func settledRowRenders(timeout: TimeInterval = 10) async throws -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        var previous = try rowRenders()
        while Date() < deadline {
            try await hammer.wait(0.6)
            let current = try rowRenders()
            if current > 0 && current == previous { return current }
            previous = current
        }
        XCTFail("Gram row renders did not settle on a positive count; last read \(previous)")
        return previous
    }

    /// In-process version of `HerdrUITests/GramTests/testGramSearchFiltersTheInbox`.
    func testGramSearchFiltersTheInbox() async throws {
        try await launchGram()
        assertFound(await waitForLabel("clientloop", timeout: 10),
                        "the newest agent->owner message should render before filtering")

        let field = try await openSearchField()
        try await tap(field)
        try await type("Digest")

        assertFound(await waitForLabel("trend-scout", timeout: 3),
                        "the matching message should survive the filter")
        assertHolds(await waitUntilGone(label: "clientloop", timeout: 5),
                      "a message matching nothing in the search should be filtered out")

        try await hammer.keyPress(.deleteOrBackspace, numberOfTimes: 6)
        try await type("zzzz")
        assertFound(await waitForLabel("No matches", timeout: 5),
                        "a filter matching no message should say so")

        try await hammer.keyPress(.deleteOrBackspace, numberOfTimes: 4)
        assertFound(await waitForLabel("clientloop", timeout: 5),
                        "clearing the search should bring the filtered-out messages back")
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(id: "gram-bubble-g1")?.isHittable == true },
                      "clearing the search should return the feed to the newest message, on screen")

        try await type("zzzz")
        assertFound(await waitForLabel("No matches", timeout: 5))
        if hasSidebar {
            try await tap(try XCTUnwrap(button(label: "Clear search")))
        } else {
            try await tap(try XCTUnwrap(button(id: "gram-search")))
            assertHolds(await waitUntilGone(id: "gram-search-field", timeout: 5),
                          "closing should dismiss the field")
        }
        assertFound(await waitForLabel("clientloop", timeout: 5),
                        "clearing or closing search should restore the unfiltered list")
    }

    /// In-process version of `HerdrUITests/GramTests/testTypingInTheComposerDoesNotReRenderTheRows`.
    func testTypingInTheComposerDoesNotReRenderTheRows() async throws {
        try await launchGram()
        assertFound(await waitForLabel("clientloop", timeout: 10))
        let field = try require(await waitForID("gram-composer-input", timeout: 5))
        try await tap(field)

        let before = try await settledRowRenders()
        try await type("abcdefghij")
        try await hammer.wait(1.5)
        let spent = try rowRenders() - before
        XCTAssertGreaterThanOrEqual(spent, 0, "the Gram row counter went backwards")
        XCTAssertLessThanOrEqual(spent, 5, "typing should not re-render the feed's rows; spent \(spent)")
    }

    /// In-process version of `HerdrUITests/GramTests/testGramScrollingToTheTopLoadsOneOlderPage`.
    func testGramScrollingToTheTopLoadsOneOlderPage() async throws {
        try await launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])
        let feed = try require(await waitForID("gram-feed", timeout: 10), "the Gram feed should load")
        assertFound(await waitForLabel("Great, ship it.", timeout: 5), "the first page should load")
        assertFound(await waitForID("gram-feed-messages", timeout: 5),
                        "the feed should report its message count")
        if !hasSidebar {
            assertHolds(await waitForMessageCount(12, timeout: 2),
                          "opening should not load an older page")
        }

        var paged = await waitForMessageCount(36, timeout: 2)
        for _ in 0..<8 where !paged {
            try await hammer.fingerSwipe(at: feed.frame, direction: .down, distance: 300, duration: 0.4)
            paged = await waitForMessageCount(36, timeout: 3)
        }
        XCTAssertTrue(paged, "reaching the top should load the older page (12 + 24 messages)")

        await waitForPlaceRestored(at: "g9")
        let previousTop = await waitForNode(timeout: 3) {
            ($0.label ?? "").hasPrefix("Picked up the deploy ticket.") && $0.isHittable
        }
        XCTAssertNotNil(previousTop,
                        "the message that was on top should stay on screen after the older page lands")

        try await hammer.wait(2)
        XCTAssertEqual(node(id: "gram-feed-messages")?.value, "36 messages",
                       "exactly one older page should load")

        var olderOldest: ElementSnapshot?
        for _ in 0..<10 where olderOldest == nil {
            olderOldest = node { ($0.label ?? "").hasPrefix("Older page: release planning starts here.") && $0.isHittable }
            if olderOldest == nil {
                try await hammer.fingerSwipe(at: feed.frame, direction: .down, distance: 300, duration: 0.4)
            }
        }
        XCTAssertNotNil(olderOldest, "the older page's oldest message should appear")
    }

    /// In-process version of `HerdrUITests/GramTests/testGramStillPagesAfterATabRoundTrip`.
    func testGramStillPagesAfterATabRoundTrip() async throws {
        try XCTSkipIf(hasSidebar, "iPad/Mac show Gram in the split view, not a tab")
        try await launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1", "HERDR_MOCK_GRAM_READ": "1"])

        let feed = try require(await waitForID("gram-feed", timeout: 10), "the Gram feed should load")
        assertFound(await waitForID("gram-feed-messages", timeout: 5))
        assertHolds(await waitForMessageCount(12, timeout: 5), "the first page only")
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(label: "Great, ship it.")?.isHittable == true },
                      "the feed opens at the newest message")

        try await tap(try XCTUnwrap(button(label: "Agents")))
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(label: "Great, ship it.")?.isHittable != true },
                      "the Agents tab should cover Gram")

        // The tab bar's Gram button (lowest on screen on iPhone).
        let gramTabs = nodes { $0.label == "Gram" && $0.traits.contains(.button) && $0.isHittable }
        try await tap(try XCTUnwrap(gramTabs.max { $0.frame.midY < $1.frame.midY }))
        assertHolds(await waitUntilTrue(timeout: 5) { self.node(label: "Great, ship it.")?.isHittable == true },
                      "back on Gram, the feed is still at the newest message")
        assertHolds(await waitForMessageCount(12, timeout: 2), "coming back loads nothing")

        var paged = await waitForMessageCount(36, timeout: 2)
        for _ in 0..<8 where !paged {
            try await hammer.fingerSwipe(at: feed.frame, direction: .down, distance: 300, duration: 0.4)
            paged = await waitForMessageCount(36, timeout: 3)
        }
        XCTAssertTrue(paged, "after a tab round trip, reaching the top should still load the older page")

        await waitForPlaceRestored(at: "g9")
        let previousTop = await waitForNode(timeout: 3) {
            ($0.label ?? "").hasPrefix("Picked up the deploy ticket.") && $0.isHittable
        }
        XCTAssertNotNil(previousTop,
                        "the message that was on top should stay on screen after the older page lands")
        try await hammer.wait(2)
        XCTAssertEqual(node(id: "gram-feed-messages")?.value, "36 messages",
                       "exactly one older page should load")
    }

    /// In-process version of `HerdrUITests/GramTests/testTappingTheSelectedGramTabGoesToTheNewestMessage`.
    func testTappingTheSelectedGramTabGoesToTheNewestMessage() async throws {
        try await launchGram(environment: ["HERDR_MOCK_GRAM_PAGED": "1"])
        let feed = try require(await waitForID("gram-feed", timeout: 10), "the Gram feed should load")
        assertFound(await waitForLabel("Great, ship it.", timeout: 5),
                        "the newest message should be laid out")
        await assertOpensAtTheUnreadRule(count: 3)

        func onScreen(_ predicate: (ElementSnapshot) -> Bool) -> Bool {
            guard let currentFeed = node(id: "gram-feed"),
                  let item = node(matching: predicate)
            else { return false }
            return item.isHittable
                && item.frame.minY >= currentFeed.frame.minY
                && item.frame.maxY <= currentFeed.frame.maxY
        }

        let isOlderOldest: (ElementSnapshot) -> Bool = {
            ($0.label ?? "").hasPrefix("Older page: release planning starts here.")
        }
        let isNewest: (ElementSnapshot) -> Bool = { $0.label == "Great, ship it." }

        for _ in 0..<16 where !onScreen(isOlderOldest) {
            try await hammer.fingerSwipe(at: feed.frame, direction: .down, distance: 300, duration: 0.4)
        }
        XCTAssertTrue(onScreen(isOlderOldest), "the older page's oldest message should be on screen")
        try await hammer.wait(2)
        XCTAssertFalse(onScreen(isNewest), "the newest message is off screen at the top")

        let gramButtons = nodes { $0.label == "Gram" && $0.traits.contains(.button) && $0.isHittable }
        let targetTab = hasSidebar ? gramButtons.first : gramButtons.max { $0.frame.midY < $1.frame.midY }
        try await tap(try XCTUnwrap(targetTab))

        assertHolds(await waitUntilTrue(timeout: 5) { onScreen(isNewest) },
                      "tapping the selected Gram tab should go to the newest message")
        try await hammer.wait(1)
        XCTAssertTrue(onScreen(isNewest), "the feed should stay at the newest message")
        XCTAssertFalse(node(matching: isOlderOldest)?.isHittable == true,
                       "the feed should not be at the oldest messages")
    }
}
