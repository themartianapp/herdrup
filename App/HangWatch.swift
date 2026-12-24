import Foundation
import HerdrKit

/// Finds out what redraws while the main thread hangs.
///
/// iOS's own report of a hung app that was closed holds one stack, which names the view being
/// drawn at that moment but not the state that keeps it drawing. So a background timer asks the
/// main queue for a sign of life; when none came for two seconds, the watched views' bodies hand
/// their values to a `HangTally` (`trace`), and after a short sample the names of the ones that
/// kept changing go out as one crash report, under the same Settings switch.
enum HangWatch {
    private static let tick: TimeInterval = 1
    private static let hungTicks = 2
    private static let sampleTicks = 2
    private static let maxReports = 3

    private static let queue = DispatchQueue(label: "dev.herdr.hang-watch", qos: .userInitiated)
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    /// Written by the watch queue, read by every watched body without the lock: a body that
    /// misses the change is counted from its next evaluation on.
    nonisolated(unsafe) private static var tracing = false
    private static let lock = NSLock()
    nonisolated(unsafe) private static var tally = HangTally()

    /// First line of a watched view's body. `values` is only evaluated during a hang.
    @inline(__always)
    static func trace(_ view: String, id: String = "", _ values: @autoclosure () -> KeyValuePairs<String, AnyHashable> = [:]) {
        if tracing { record(view, id: id, values()) }
    }

    private static func record(_ view: String, id: String, _ values: KeyValuePairs<String, AnyHashable>) {
        lock.withLock {
            tally.add(view: view, id: id, values: values.map { ($0.key, $0.value.hashValue) })
        }
    }

    /// `report` gets the names, off the main thread, which may still be hung.
    static func start(report: @escaping @Sendable (String) -> Void) {
        let watch = Watch(report: report)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + tick, repeating: tick, leeway: .milliseconds(100))
        timer.setEventHandler { watch.tick() }
        timer.resume()
        Self.timer = timer
    }

    /// Used on `queue` only.
    private final class Watch: @unchecked Sendable {
        let report: @Sendable (String) -> Void
        /// Ticks since the main queue was asked and did not answer; nil while none is asked.
        /// Counting ticks instead of time leaves out the time the app was suspended.
        var unanswered: Int?
        /// Ticks sampled so far; nil while not sampling.
        var sampled: Int?
        var reports = 0

        init(report: @escaping @Sendable (String) -> Void) { self.report = report }

        func tick() {
            if let ticks = sampled {
                sampled = ticks + 1
                if ticks + 1 >= HangWatch.sampleTicks { finish() }
            }
            guard let waited = unanswered else {
                unanswered = 0
                DispatchQueue.main.async { HangWatch.queue.async { self.unanswered = nil } }
                return
            }
            unanswered = waited + 1
            if waited + 1 == HangWatch.hungTicks, sampled == nil, reports < HangWatch.maxReports {
                HangWatch.lock.withLock { HangWatch.tally = HangTally() }
                sampled = 0
                HangWatch.tracing = true
            }
        }

        private func finish() {
            HangWatch.tracing = false
            sampled = nil
            reports += 1
            let seconds = Int(Double(HangWatch.hungTicks + HangWatch.sampleTicks) * HangWatch.tick)
            report(HangWatch.lock.withLock { HangWatch.tally.summary(seconds: seconds) })
        }
    }
}
