import XCTest
import UIKit

extension XCUIApplication {
    /// The app under test, with animations off (`HERDR_NO_ANIMATIONS`, App/UITestMotion.swift):
    /// no UIKit or SwiftUI animation, layers at 100x, a steady terminal caret. Each action's
    /// "wait for the app to idle" otherwise waits out every animation, and a blinking caret
    /// or a turning ring never lets it finish (60 s a tap). A test that is about motion
    /// launches with `HERDR_NO_ANIMATIONS=0`.
    ///
    /// `OS_ACTIVITY_MODE=disable` turns off the unified log in the app process. Xcode streams
    /// that log live into the result bundle, and nearly all of it is XCTest's own accessibility
    /// server answering each query ("Fetching AX attributes ..."): ~980 MB and 8.3M lines per
    /// iphone-app job, 0.2 MB without it. The simulator's diagnosticd shipping it burned several
    /// cores per job.
    static func forUITest() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_NO_ANIMATIONS"] = "1"
        app.launchEnvironment["OS_ACTIVITY_MODE"] = "disable"
        return app
    }

    /// Launch environment for a fresh app in a test that counts what redraws. SwiftUI works out
    /// how to compare a view's values on a low-priority background queue, and until that is done
    /// it redraws the view instead of asking its `==`. On a loaded Mac that outlasted the action
    /// under test, so unchanged rows counted as redrawn (660-780 roster rows instead of 50-88;
    /// holding that queue up reproduces it every time). This has it done at once.
    static let comparesViewsAtOnce = ["AG_ASYNC_LAYOUTS": "0"]

    /// A new app launched into the `HERDR_SCREENSHOT_MOCK` fixture `mock`, with
    /// `environment` added to its launch environment. `mock` wins over a
    /// `HERDR_SCREENSHOT_MOCK` in `environment`, as in `TerminalInteractionTestCase.launch`
    /// without reuse, so reusing an app changes how long it lives, never which fixture it shows.
    /// On iPad, a window an earlier test or job left behind is returned to full screen
    /// first (FullScreen.swift): one frame read when it is already full screen.
    static func launched(mock: String, environment: [String: String] = [:],
                         arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication.forUITest()
        app.launchArguments += arguments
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
    /// `uitest-generation`, `<token>:<resets>@<digest of its configuration>`. When the running
    /// app is that one, in front, launched with that key and nothing else launched or changed
    /// its environment since, this leaves the configuration for the next generation in the
    /// simulator's shared resources directory (`UITestNotification.Config`), posts the app's
    /// reset notification (App/UITestReset.swift) and returns only once the probe reads the
    /// next generation with that configuration's digest: the reset finished and the app runs
    /// what this test asked for. A probe of this app reading another configuration fails the
    /// test. Otherwise, or with `fresh`,
    /// a fresh launch. A reset that failed closed (the probe reads `:dirty`, work of the test
    /// before still running past the drain's bound) fails this test, so a regression that
    /// dirties every reset shows instead of passing as slower fresh launches (herdr-app's
    /// #1061 review); its retry launches fresh. One that never finishes fails the test too.
    /// `duringReset` runs right after the reset notification is posted, before this waits for
    /// the next generation, with the generation's probe and the label it reads until the reset
    /// is done.
    ///
    /// With `acrossConfigurations`, the launch key is the mock and the values of
    /// `UITestNotification.launchOnlyKeys` only: an app another such call launched or reset is
    /// reset into this `environment` even when other `HERDR_*` entries differ, since the app
    /// reads those each time or per configuration (`UITestConfig.cached`). For classes whose
    /// mocks Tools/ci/uitest_config_lint.py has drained; both calls must opt in.
    static func reused(mock: String, environment: [String: String] = [:], fresh: Bool = false,
                       acrossConfigurations: Bool = false,
                       duringReset: ((_ generation: XCUIElement, _ current: String) -> Void)? = nil) -> XCUIApplication {
        // The launch key holds what the app gets: `mock` decides the fixture (`launched`).
        var environment = environment
        environment["HERDR_SCREENSHOT_MOCK"] = nil
        if !fresh, let last = ReusedApp.last, last.mock == mock,
           last.sameLaunch(environment, acrossConfigurations: acrossConfigurations),
           last.app.launchEnvironment == last.launchedWith, last.app.state == .runningForeground {
            // By identifier only: a string subscript also compares labels and values, and
            // that walk can time out after the app was reactivated (`terminalSurface`).
            let probe = last.app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == %@", "uitest-generation"))
                .firstMatch
            let current = UITestNotification.probeLabel(
                token: last.token, generation: last.generation,
                digest: UITestNotification.configDigest(last.configuration))
            let shown = probe.exists ? probe.label : ""
            if shown != current, shown.hasPrefix("\(last.token):") {
                XCTFail("the reused app runs another configuration than it was given: probe says \(shown), expected \(current)")
            }
            // What a fresh launch with `environment` would get: the launch's own entries (the
            // token, `HERDR_NO_ANIMATIONS`, the mock) with the last caller's replaced by this one's.
            let configuration = last.configuration
                .filter { last.environment[$0.key] == nil }
                .merging(environment) { _, new in new }
            let digest = UITestNotification.configDigest(configuration)
            if shown == current, sendConfig(configuration, generation: last.generation + 1, token: last.token) {
                ReusedApp.last = nil
                // The simulator's apps and this runner share one Darwin notification center.
                CFNotificationCenterPostNotification(
                    CFNotificationCenterGetDarwinNotifyCenter(),
                    CFNotificationName(UITestNotification.reset(token: last.token) as CFString),
                    nil, nil, true)
                duringReset?(probe, current)
                let next = UITestNotification.probeLabel(token: last.token, generation: last.generation + 1, digest: digest)
                let dirty = UITestNotification.dirtyPrefix(of: current)
                var label = ""
                _ = poll(15, every: 0.1) {
                    label = probe.exists ? probe.label : "nothing"
                    return label == next || label.hasPrefix(dirty)
                }
                if label == next {
                    var reused = last
                    reused.generation += 1
                    reused.environment = environment
                    reused.configuration = configuration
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
        ReusedApp.last = ReusedApp(app: app, mock: mock, acrossConfigurations: acrossConfigurations,
                                   environment: environment, launchedWith: app.launchEnvironment,
                                   configuration: app.launchEnvironment, token: token, generation: 0)
        return app
    }

    /// Leaves `environment` (its `HERDR_*` entries) for the reset to `generation` of the app
    /// launched with `token`; false, and the test failed, when the file cannot be written.
    private static func sendConfig(_ environment: [String: String], generation: Int, token: String) -> Bool {
        guard let directory = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] else {
            XCTFail("no SIMULATOR_SHARED_RESOURCES_DIRECTORY to hand the reused app its configuration")
            return false
        }
        let config = UITestNotification.Config(generation: generation, environment: environment)
        let file = UITestNotification.configFile(token: token, in: directory)
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(config).write(to: file, options: .atomic)
            return true
        } catch {
            XCTFail("could not hand the reused app its configuration at \(file.path): \(error)")
            return false
        }
    }

    /// Holds or releases the resize gate of the app `reused` launched last, or of the one it is
    /// resetting (App/TerminalInteractionHarness.swift `TerminalInteractionDriver.gate`).
    static func holdResizes(_ action: UITestNotification.GateAction, token: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(UITestNotification.gate(action, token: token) as CFString),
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

/// The app `XCUIApplication.reused(mock:environment:fresh:acrossConfigurations:)` launched or
/// reset last: its mock, whether it was launched to be reset across configurations, the
/// caller's environment it now runs, the full environment it was launched with and the one it
/// now runs (the launch's, then each reset's), its launch token and the generation its probe
/// reads. Nil after a reset that did not finish.
private struct ReusedApp {
    static var last: ReusedApp?

    let app: XCUIApplication
    let mock: String
    let acrossConfigurations: Bool
    var environment: [String: String]
    let launchedWith: [String: String]
    var configuration: [String: String]
    let token: String
    var generation: Int

    /// Whether a test asking for `environment` may have this app: the same environment, or,
    /// when both calls reuse across configurations, the same launch-only entries.
    func sameLaunch(_ environment: [String: String], acrossConfigurations: Bool) -> Bool {
        if environment == self.environment { return true }
        return acrossConfigurations && self.acrossConfigurations
            && UITestNotification.launchOnly(environment) == UITestNotification.launchOnly(self.environment)
    }
}
