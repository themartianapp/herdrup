import XCTest

/// Films the owner's share steps at a human pace, animations on (side branch, not for main).
final class ShareFilm: XCTestCase {
    func testShareSteps() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["HERDR_SCREENSHOT_MOCK": "share", "HERDR_MOCK_OWNER_NAME": "Jerry",
                                 "HERDR_MOCK_STILL": "1", "HERDR_NO_ANIMATIONS": "0"]
        app.launch()
        func element(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
        func shot(_ name: String) {
            let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            picture.name = name
            picture.lifetime = .keepAlways
            add(picture)
        }
        let menu = element("terminal-actions")
        XCTAssertTrue(menu.waitForExistence(timeout: 40))
        pause(2)
        shot("1-agent")
        let item = app.buttons["Share with someone"]
        for _ in 0..<3 where !item.exists {
            menu.tap()
            _ = item.waitForExistence(timeout: 3)
        }
        pause(1)
        item.tap()
        let field = element("guest-share-name")
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        pause(1)
        field.tap()
        for letter in "alan" { field.typeText(String(letter)) }
        pause(1)
        shot("2-name")
        element("guest-share-create").tap()
        XCTAssertTrue(element("guest-invite-qr").waitForExistence(timeout: 30))
        pause(3)
        shot("3-invite")
    }
}
