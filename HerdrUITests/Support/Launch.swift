import XCTest
import UIKit

extension XCUIApplication {
    /// The app under test, with animations off (`HERDR_NO_ANIMATIONS`, App/UITestMotion.swift):
    /// no UIKit or SwiftUI animation, layers at 100x, a steady terminal caret. Each action's
    /// "wait for the app to idle" otherwise waits out every animation, and a blinking caret
    /// or a turning ring never lets it finish (60 s a tap). A test that is about motion
    /// launches with `HERDR_NO_ANIMATIONS=0`.
    static func forUITest() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_NO_ANIMATIONS"] = "1"
        return app
    }

    /// A new app launched into the `HERDR_SCREENSHOT_MOCK` fixture `mock`, with
    /// `environment` added to its launch environment (a key there wins over the mock).
    /// On iPad, a window an earlier test or job left behind is returned to full screen
    /// first (FullScreen.swift): one frame read when it is already full screen.
    static func launched(mock: String, environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = mock
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }
        return app
    }

    /// The `mock` fixture as a fresh launch shows it, from the running app when it can be:
    /// a launch costs about 5 s (XCUITest's automation session, ending the previous app,
    /// waiting for idle), so tests that share a mock and add no environment of their own
    /// share one app. The app this launched (`HERDR_UITEST_REUSE=<token>`) draws the probe
    /// `uitest-generation`, `<token>:<resets>`. When the running app is that one and nothing
    /// else launched since, this posts the app's reset notification (App/UITestReset.swift)
    /// and returns only once the probe reads the next generation: the reset finished.
    /// Otherwise, a fresh launch. A reset that never finishes fails the test.
    static func reused(mock: String) -> XCUIApplication {
        if let last = ReusedApp.last, last.mock == mock, last.app.state == .runningForeground {
            let probe = last.app.descendants(matching: .any)["uitest-generation"].firstMatch
            if probe.exists, probe.label == "\(last.token):\(last.generation)" {
                ReusedApp.last = nil
                // UITestReset.resetNotification(token:); the simulator's apps and this runner
                // share one Darwin notification center.
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName("com.jerryfane.herdr.uitest-reset.\(last.token)" as CFString),
                    nil, nil, true)
                let next = "\(last.token):\(last.generation + 1)"
                guard poll(15, every: 0.1, { probe.exists && probe.label == next }) else {
                    XCTFail("the reused app never finished its reset; probe says \(probe.exists ? probe.label : "nothing")")
                    return last.app
                }
                ReusedApp.last = (last.app, mock, last.token, last.generation + 1)
                return last.app
            }
        }
        let token = UUID().uuidString
        let app = launched(mock: mock, environment: ["HERDR_UITEST_REUSE": token])
        ReusedApp.last = (app, mock, token, 0)
        return app
    }

    var terminalSurface: XCUIElement {
        // String subscripts also compare labels/values. A first-match walk can
        // time out fetching those unrelated attributes after app reactivation.
        descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", "terminal-surface"))
            .firstMatch
    }
}

/// The app `XCUIApplication.reused(mock:)` launched or reset last: its mock, its launch token
/// and the generation its probe reads. Nil after a reset that did not finish.
private enum ReusedApp {
    static var last: (app: XCUIApplication, mock: String, token: String, generation: Int)?
}
