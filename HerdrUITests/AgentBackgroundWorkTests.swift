import XCTest

/// Option D background-work indicators on idle agent rows and the Idle disclosure row,
/// over the `list` mock with `HERDR_MOCK_BACKGROUND_WORK=1`:
/// - `w3:p2` (`aste-screener`, idle): total 3
/// - `w4:p1` (`discovery`, idle): total 1
/// - `w4:p2` (`bank-qa`, done -> idle): absent
/// - `w3:p1` (`clientloop`, idle): all zeros
/// - `w2:p2` (`herdr-app`, working): total 2 (suppressed on Working rows)
final class AgentBackgroundWorkTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    private func scrollTo(_ target: XCUIElement, in app: XCUIApplication, swipes: Int = 5) {
        let scroll = app.scrollViews["agent-roster-scroll"]
        for _ in 0..<swipes where !(target.exists && target.isHittable) {
            scroll.swipeUp(velocity: .slow)
        }
    }

    func testIdleRowsAndDisclosureShowBackgroundWorkIndicators() {
        let app = XCUIApplication.launched(mock: "list", environment: [
            "HERDR_MOCK_BACKGROUND_WORK": "1",
        ])

        XCTAssertTrue(app.staticTexts["herdr-app"].firstMatch.exists(within: 15),
                      "the roster should load")

        // Working rows already spin on the avatar badge, so no inline background-work mark.
        XCTAssertFalse(element(app, "agent-row-background-w2:p2").exists,
                       "working rows must not show the background-work indicator")

        let idleDisclosure = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Idle,")).firstMatch
        scrollTo(idleDisclosure, in: app)
        XCTAssertTrue(idleDisclosure.exists(within: 5), "the collapsed Idle disclosure should appear")
        XCTAssertEqual(idleDisclosure.value as? String, "collapsed")

        let idleBadge = element(app, "idle-background-work")
        XCTAssertTrue(idleBadge.exists(within: 4),
                      "the collapsed Idle disclosure should show the background-work count")
        XCTAssertEqual(idleBadge.label, "2 with background work")
        attach(app, "bgwork-idle-closed")

        // Open Idle and verify the two active idle rows, the plain/zero idle rows, and the open header.
        idleDisclosure.tap()
        let firstIdleRow = element(app, "agent-row-w3:p2")
        scrollTo(firstIdleRow, in: app)
        XCTAssertTrue(firstIdleRow.exists(within: 5), "tapping Idle should reveal its agents")
        XCTAssertEqual(idleDisclosure.value as? String, "expanded")
        XCTAssertTrue(idleBadge.exists, "the open Idle disclosure keeps its background-work count")
        XCTAssertEqual(idleBadge.label, "2 with background work")

        let threeMarker = element(app, "agent-row-background-w3:p2")
        XCTAssertTrue(threeMarker.exists(within: 4), "w3:p2 should show its background-work count")
        XCTAssertEqual(threeMarker.label, "3 running in background")

        let oneRow = element(app, "agent-row-w4:p1")
        scrollTo(oneRow, in: app)
        let oneMarker = element(app, "agent-row-background-w4:p1")
        XCTAssertTrue(oneMarker.exists(within: 4), "w4:p1 should show its background-work count")
        XCTAssertEqual(oneMarker.label, "1 running in background")

        let plainRow = element(app, "agent-row-w4:p2")
        scrollTo(plainRow, in: app)
        XCTAssertTrue(plainRow.exists(within: 4), "plain idle row w4:p2 should be listed")
        XCTAssertFalse(element(app, "agent-row-background-w4:p2").exists,
                       "an idle agent without background_work must show no indicator")
        XCTAssertFalse(element(app, "agent-row-background-w3:p1").exists,
                       "an idle agent with all-zero background_work must show no indicator")

        attach(app, "bgwork-idle-open")
    }
}
