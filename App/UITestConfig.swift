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

    /// True when the app is the host of `HerdrInAppTests`, whose tests swap mock and environment
    /// inside the running app. The app then uses the resettable root (`UITestReuseApp`) with
    /// animations off, as UI tests do. `HerdrFontTests` keeps the plain app.
    static let hostsInAppTests =
        ProcessInfo.processInfo.environment["XCTestBundlePath"]?.contains("HerdrInAppTests") == true

    /// Values derived from the configuration, by the line that derives them (`cached`).
    private static var derived: [String: Any] = [:]
    /// Applies so far: a value made from an earlier configuration is not kept.
    private static var applied = 0

    /// Replaces the configuration (`UITestNotification.Config.entries`) with `config`'s,
    /// keeping the process's other entries (the simulator's and the system's), and forgets
    /// every `cached` value. Only the reuse reset calls this, with the view tree down.
    static func apply(_ config: UITestNotification.Config) {
        let others = ProcessInfo.processInfo.environment.filter { !UITestNotification.Config.isEntry($0.key) }
        let next = others.merging(UITestNotification.Config.entries(of: config.environment)) { _, new in new }
        lock.withLock {
            current = next
            derived = [:]
            applied += 1
        }
    }

    /// `make()`'s value, made once per configuration: the first read after launch or after a
    /// reset's `apply` makes it, later reads get the same value. For what a fresh process makes
    /// once from its launch environment (a failure counter, a one-time defaults reset) and a
    /// reused app must make again for the next test's configuration. Write it inside a computed
    /// property or function, never a `static let`: the lint (Tools/ci/uitest_config_lint.py)
    /// sees the read there as made each time, which is what this keeps true across resets.
    static func cached<T>(file: String = #fileID, line: Int = #line, _ make: () -> T) -> T {
        let key = "\(file):\(line)"
        let (known, epoch) = lock.withLock { (derived[key], applied) }
        if let value = known as? T { return value }
        // Made outside the lock: `make` may read the configuration or another cached value.
        let value = make()
        return lock.withLock {
            guard applied == epoch else { return value }
            if let first = derived[key] as? T { return first }
            derived[key] = value
            return value
        }
    }
}
#endif
