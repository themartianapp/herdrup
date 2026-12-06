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
    /// `environment` added to its launch environment. `mock` wins over a
    /// `HERDR_SCREENSHOT_MOCK` in `environment`, as in `TerminalInteractionTestCase.launch`
    /// without reuse, so reusing an app changes how long it lives, never which fixture it shows.
    /// On iPad, a window an earlier test or job left behind is returned to full screen
    /// first (FullScreen.swift): one frame read when it is already full screen.
    static func launched(mock: String, environment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchEnvironment.merge(environment) { _, new in new }
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = mock
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad, app.windows.firstMatch.exists(within: 10), !app.isFullScreen {
            app.restoreFullScreen()
        }
        return app
    }

    /// The `mock` fixture with `environment`, as a fresh launch shows it, from the running app
    /// when it can be: a launch costs about 5 s (XCUITest's automation session, ending the
    /// previous app, waiting for idle), so tests that share a launch key (the mock and the
    /// exact environment, `HERDR_NO_ANIMATIONS` included: it cannot change in a running app)
    /// share one app. The app this launched (`HERDR_UITEST_REUSE=<token>`) draws the probe
    /// `uitest-generation`, `<token>:<resets>`. When the running app is that one, in front,
    /// launched with that key and nothing else launched or changed its environment since,
    /// this posts the app's reset notification (App/UITestReset.swift) and returns only once
    /// the probe reads the next generation: the reset finished. Otherwise, or with `fresh`,
    /// a fresh launch. A reset that failed closed (the probe reads `:dirty`, work of the test
    /// before still running past the drain's bound) fails this test, so a regression that
    /// dirties every reset shows instead of passing as slower fresh launches (herdr-app's
    /// #1061 review); its retry launches fresh. One that never finishes fails the test too.
    /// `duringReset` runs right after the reset notification is posted, before this waits for
    /// the next generation, with the generation's probe and the label it reads until the reset
    /// is done.
    static func reused(mock: String, environment: [String: String] = [:], fresh: Bool = false,
                       duringReset: ((_ generation: XCUIElement, _ current: String) -> Void)? = nil) -> XCUIApplication {
        // The launch key holds what the app gets: `mock` decides the fixture (`launched`).
        var environment = environment
        environment["HERDR_SCREENSHOT_MOCK"] = nil
        if !fresh, let last = ReusedApp.last, last.mock == mock, last.environment == environment,
           last.app.launchEnvironment == last.launchEnvironment, last.app.state == .runningForeground {
            // By identifier only: a string subscript also compares labels and values, and
            // that walk can time out after the app was reactivated (`terminalSurface`).
            let probe = last.app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@", "uitest-generation"))
                .firstMatch
            if probe.exists, probe.label == "\(last.token):\(last.generation)" {
                ReusedApp.last = nil
                // UITestReset.resetNotification(token:); the simulator's apps and this runner
                // share one Darwin notification center.
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName("com.jerryfane.herdr.uitest-reset.\(last.token)" as CFString),
                    nil, nil, true)
                duringReset?(probe, "\(last.token):\(last.generation)")
                let next = "\(last.token):\(last.generation + 1)"
                let dirty = "\(last.token):\(last.generation):dirty"
                var label = ""
                _ = poll(15, every: 0.1) {
                    label = probe.exists ? probe.label : "nothing"
                    return label == next || label.hasPrefix(dirty)
                }
                if label == next {
                    var reused = last
                    reused.generation += 1
                    ReusedApp.last = reused
                    return last.app
                }
                guard label.hasPrefix(dirty) else {
                    XCTFail("the reused app never finished its reset; probe says \(label)")
                    return last.app
                }
                // Its terminal work did not drain: the app stays down. Say so, then launch a
                // clean one for whatever of the test still runs.
                XCTFail("the reused app's reset failed closed: \(label)")
            }
        }
        let token = UUID().uuidString
        var launchEnvironment = environment
        launchEnvironment["HERDR_UITEST_REUSE"] = token
        let app = launched(mock: mock, environment: launchEnvironment)
        ReusedApp.last = ReusedApp(app: app, mock: mock, environment: environment,
                                   launchEnvironment: app.launchEnvironment, token: token, generation: 0)
        return app
    }

    /// Holds or releases the resize gate of the app `reused` launched last, or of the one it is
    /// resetting (App/TerminalInteractionHarness.swift `TerminalInteractionDriver.gate`;
    /// `UITestReset.gateNotification`, change both together). `hold` is false to release.
    static func holdResizes(_ hold: Bool, token: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName("com.jerryfane.herdr.uitest-gate-\(hold ? "hold" : "release").\(token)" as CFString),
            nil, nil, true)
    }

    /// The reuse token of the app `reused` launched or reset last, nil when none is current.
    static var reuseToken: String? { ReusedApp.last?.token }

    var terminalSurface: XCUIElement {
        // String subscripts also compare labels/values. A first-match walk can
        // time out fetching those unrelated attributes after app reactivation.
        descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == %@", "terminal-surface"))
            .firstMatch
    }
}

/// The app `XCUIApplication.reused(mock:environment:fresh:)` launched or reset last: its
/// launch key (mock and the caller's environment), the full environment it was launched
/// with, its launch token and the generation its probe reads. Nil after a reset that did
/// not finish.
private struct ReusedApp {
    static var last: ReusedApp?

    let app: XCUIApplication
    let mock: String
    let environment: [String: String]
    let launchEnvironment: [String: String]
    let token: String
    var generation: Int
}
