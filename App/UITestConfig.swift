#if DEBUG
import Foundation

/// The launch configuration UI tests give the app: the one source every launch-config read in
/// `App/` goes through, so a reused app can be given the next test's configuration without a
/// relaunch (the key-agnostic reset).
///
/// DEBUG only, like every read it serves: a release build has no UI-test configuration.
/// `Tools/ci/test_uitest_config.py` (Linux CI) keeps it the only reader of the process
/// environment in `App/` and keeps it and its readers inside `#if DEBUG`.
enum UITestConfig {
    private static let lock = NSLock()
    private static var current = ProcessInfo.processInfo.environment

    /// The launch environment, or the configuration the last reset applied.
    static var environment: [String: String] { lock.withLock { current } }

    /// The process's launch arguments. They set UserDefaults' argument domain, which no
    /// running process can change, so a test that passes any launches fresh.
    static var arguments: [String] { ProcessInfo.processInfo.arguments }

    /// The simulator's shared resources directory, where a test leaves the next
    /// configuration (`UITestNotification.configFile`), or nil outside a simulator.
    static var sharedDirectory: String? { ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] }

    /// Replaces every `HERDR_*` entry with `herdr`'s, keeping the process's others (the
    /// simulator's and the system's). Only the reuse reset calls this, with the view tree down.
    static func apply(herdr: [String: String]) {
        let base = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("HERDR_") }
        let next = base.merging(herdr.filter { $0.key.hasPrefix("HERDR_") }) { _, new in new }
        lock.withLock { current = next }
    }
}
#endif
