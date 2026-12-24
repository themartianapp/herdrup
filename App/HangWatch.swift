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

    private static let queue = DispatchQueue(label: "dev.herdr.hang-watch", qos: .userInitiated)
    /// Used on `queue` only.
    nonisolated(unsafe) private static var timer: DispatchSourceTimer?

    /// Written by the watch queue, read by every watched body without the lock: a body that
    /// misses the change is counted from its next evaluation on.
    nonisolated(unsafe) private static var tracing = false
    private static let lock = NSLock()
    nonisolated(unsafe) private static var tally = HangTally()

    /// First line of a watched view's body. `id` tells apart views of one type mounted together
    /// ("" for a view that exists once or has no values). Both are only evaluated during a hang.
    @inline(__always)
    static func trace(_ view: String, id: @autoclosure () -> String, _ values: @autoclosure () -> KeyValuePairs<String, AnyHashable> = [:]) {
        if tracing { record(view, id: id(), values()) }
    }

    private static func record(_ view: String, id: String, _ values: KeyValuePairs<String, AnyHashable>) {
        lock.withLock {
            tally.add(view: view, id: id, values: values.map { ($0.key, $0.value.hashValue) })
        }
    }

    /// `report` gets the names, off the main thread, which may still be hung. Replaces a watch
    /// already running.
    static func start(report: @escaping @Sendable (String) -> Void) {
        stop()
        queue.async {
            let watch = Watch(report: report)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + tick, repeating: tick, leeway: .milliseconds(100))
            timer.setEventHandler { watch.tick() }
            timer.resume()
            Self.timer = timer
        }
    }

    static func stop() {
        queue.async {
            timer?.cancel()
            timer = nil
            tracing = false
        }
    }

    /// Used on `queue` only.
    private final class Watch: @unchecked Sendable {
        let report: @Sendable (String) -> Void
        var phase = HangPhase()

        init(report: @escaping @Sendable (String) -> Void) { self.report = report }

        func tick() { perform(phase.tick()) }

        private func perform(_ step: HangPhase.Step) {
            switch step {
            case .none:
                break
            case .ask:
                DispatchQueue.main.async { HangWatch.queue.async { self.perform(self.phase.answered()) } }
            case .sample:
                HangWatch.lock.withLock { HangWatch.tally = HangTally() }
                HangWatch.tracing = true
            case .drop:
                HangWatch.tracing = false
            case .report(let ticks):
                HangWatch.tracing = false
                let seconds = Int(Double(ticks) * HangWatch.tick)
                report(HangWatch.lock.withLock { HangWatch.tally.summary(seconds: seconds) })
            }
        }
    }
}
