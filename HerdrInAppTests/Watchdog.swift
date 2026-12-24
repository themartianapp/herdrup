import Foundation

/// Ends a test that hangs. These tests share the app's process and macserve sets no time limit
/// per test, so one blocked main thread otherwise holds the whole job until it times out, with
/// nothing in the log. Past the limit this crashes the app with the test's name and last step;
/// the crash report shows where the main thread stands, and xcodebuild goes on with the next test.
final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var test = ""
    private var last = "setUp"
    private var run = 0

    func start(test: String, limit: TimeInterval) {
        let current = lock.withLock { () -> Int in
            self.test = test
            last = "setUp"
            run += 1
            return run
        }
        NSLog("InAppTest %@: start", test)
        // Not the main queue: that is the one that may be blocked.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + limit) { [weak self] in
            guard let self else { return }
            let hung = self.lock.withLock { self.run == current ? "\(self.test) hung for \(Int(limit)) s at: \(self.last)" : nil }
            if let hung { fatalError(hung) }
        }
    }

    func step(_ name: String) {
        let test = lock.withLock { () -> String in
            last = name
            return self.test
        }
        NSLog("InAppTest %@: %@", test, name)
    }

    func stop() {
        lock.withLock { run += 1 }
    }
}
