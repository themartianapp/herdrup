import Foundation

/// Serializes terminal key sends in tap order and cancels keys already queued behind a failure.
///
/// Shared by the full-screen agent terminal row and the chat side-panel terminal row so both
/// keep one ordering boundary, one failure-cancellation policy, and one error-message format.
@MainActor
public final class TerminalKeyQueue {
    private var tail: Task<Void, Never>?
    private var sequence = 0
    private var failureEpoch = 0

    public init() {}

    /// Waits for all keys queued before this call to finish.
    public func waitForPending() async {
        if let tail { await tail.value }
    }

    /// Cancels any keys currently queued (e.g. when switching the selected side shell).
    public func cancelPending() {
        if tail != nil { failureEpoch += 1 }
    }

    /// Formats a key-send error identically for full-screen and side-terminal key rows.
    public static func failureMessage(for error: Error, cancelledLaterKeys: Bool) -> String {
        let prefix: String
        if let apiError = error as? APIError {
            prefix = apiError.code == "timeout"
                ? "Key delivery uncertain — check the terminal"
                : "send failed: \(apiError)"
        } else {
            prefix = "Key delivery uncertain — check the terminal before trying again"
        }
        return cancelledLaterKeys ? prefix + "; later queued keys were not sent" : prefix
    }

    /// Enqueues a single key send to execute strictly after previously queued keys.
    ///
    /// If an earlier queued key fails, `onCancelled` runs instead of `operation`.
    /// If `operation` throws, `failureEpoch` advances so keys already queued behind it are
    /// cancelled, and `onFailure` receives the error and formatted message.
    @discardableResult
    public func enqueue(
        operation: @escaping @MainActor () async throws -> Void,
        onCancelled: (@MainActor () -> Void)? = nil,
        onSuccess: (@MainActor () -> Void)? = nil,
        onFailure: (@MainActor (_ error: Error, _ message: String) -> Void)? = nil
    ) -> Task<Void, Never> {
        let previous = tail
        let queuedEpoch = failureEpoch
        sequence += 1
        let mySequence = sequence
        let task = Task { @MainActor in
            if let previous { await previous.value }
            defer {
                if self.sequence == mySequence { self.tail = nil }
            }
            if self.failureEpoch != queuedEpoch {
                onCancelled?()
                return
            }
            do {
                try await operation()
                onSuccess?()
            } catch {
                self.failureEpoch += 1
                let cancelledLater = self.sequence > mySequence
                let message = Self.failureMessage(for: error, cancelledLaterKeys: cancelledLater)
                onFailure?(error, message)
            }
        }
        tail = task
        return task
    }
}
