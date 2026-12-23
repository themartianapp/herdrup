import Foundation
import Testing
@testable import HerdrKit

@Suite("TerminalKeyQueue")
struct TerminalKeyQueueTests {
    private struct TransportError: Error {}

    @Test("rapid key sends execute strictly in tap order")
    @MainActor
    func executesInOrder() async {
        let queue = TerminalKeyQueue()
        var started: [String] = []
        var finished: [String] = []

        var releaseFirst: CheckedContinuation<Void, Never>?
        let t1 = queue.enqueue(operation: {
            started.append("esc")
            await withCheckedContinuation { releaseFirst = $0 }
            finished.append("esc")
        })
        let t2 = queue.enqueue(operation: {
            started.append("enter")
            finished.append("enter")
        })

        // Yield so t1 starts and suspends while t2 waits on t1.
        await Task.yield()
        await Task.yield()
        #expect(started == ["esc"])
        #expect(finished.isEmpty)

        releaseFirst?.resume()
        await t1.value
        await t2.value
        #expect(started == ["esc", "enter"])
        #expect(finished == ["esc", "enter"])
    }

    @Test("a failed key cancels keys queued behind it and formats the failure message")
    @MainActor
    func failureCancelsLaterQueuedKeysAndAllowsRetry() async {
        let queue = TerminalKeyQueue()
        var executed: [String] = []
        var cancelled: [String] = []
        var failureMessages: [String] = []

        var releaseFirst: CheckedContinuation<Void, Never>?
        let t1 = queue.enqueue(
            operation: {
                executed.append("k1")
                await withCheckedContinuation { releaseFirst = $0 }
                throw APIError(code: "timeout", message: "timed out")
            },
            onFailure: { _, message in failureMessages.append(message) }
        )
        let t2 = queue.enqueue(
            operation: { executed.append("k2") },
            onCancelled: { cancelled.append("k2") }
        )
        let t3 = queue.enqueue(
            operation: { executed.append("k3") },
            onCancelled: { cancelled.append("k3") }
        )

        await Task.yield()
        await Task.yield()
        releaseFirst?.resume()
        await t1.value
        await t2.value
        await t3.value

        #expect(executed == ["k1"])
        #expect(cancelled == ["k2", "k3"])
        #expect(failureMessages == ["Key delivery uncertain — check the terminal; later queued keys were not sent"])

        // A new tap after the failure runs cleanly.
        var succeeded = false
        let t4 = queue.enqueue(
            operation: { executed.append("k4") },
            onSuccess: { succeeded = true }
        )
        await t4.value
        #expect(executed == ["k1", "k4"])
        #expect(succeeded)
    }

    @Test("failureMessage distinguishes timeout, APIError, and transport errors")
    @MainActor
    func failureMessageFormatting() {
        let timeout = APIError(code: "timeout", message: "deadline")
        #expect(
            TerminalKeyQueue.failureMessage(for: timeout, cancelledLaterKeys: false)
                == "Key delivery uncertain — check the terminal"
        )
        let refused = APIError(code: "pane_not_found", message: "gone")
        #expect(
            TerminalKeyQueue.failureMessage(for: refused, cancelledLaterKeys: true)
                == "send failed: \(refused); later queued keys were not sent"
        )
        #expect(
            TerminalKeyQueue.failureMessage(for: TransportError(), cancelledLaterKeys: false)
                == "Key delivery uncertain — check the terminal before trying again"
        )
    }

    @Test("waitForPending waits for queued keys and cancelPending skips queued keys")
    @MainActor
    func waitAndCancelPending() async {
        let queue = TerminalKeyQueue()
        var events: [String] = []
        var releaseFirst: CheckedContinuation<Void, Never>?

        _ = queue.enqueue(operation: {
            events.append("k1-start")
            await withCheckedContinuation { releaseFirst = $0 }
            events.append("k1-end")
        })
        _ = queue.enqueue(
            operation: { events.append("k2-ran") },
            onCancelled: { events.append("k2-cancelled") }
        )

        await Task.yield()
        await Task.yield()
        queue.cancelPending()
        releaseFirst?.resume()
        await queue.waitForPending()
        #expect(events == ["k1-start", "k1-end", "k2-cancelled"])
    }
}
