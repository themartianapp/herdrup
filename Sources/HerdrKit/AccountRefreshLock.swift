import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// One account refresh at a time across the processes that share a session (the app and its
/// share extension). The service takes each refresh token once, so a process may only present
/// the stored one while no other is between presenting it and storing its successor.
///
/// An advisory lock on a file both can open. The system drops it when its holder dies.
public struct AccountRefreshLock: Sendable {
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Runs `body` while holding the lock, after waiting for whoever holds it.
    func hold<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let path = url.path
        let work = Task {
            let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            // Closing the file releases the lock.
            defer { close(file) }
            while flock(file, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            return try await body()
        }
        #if os(iOS)
        // iOS kills a process it suspends holding a lock in the shared container: ask for the
        // time to finish, and give the refresh up when there is none left.
        let running = DispatchGroup()
        running.enter()
        defer { running.leave() }
        ProcessInfo.processInfo.performExpiringActivity(withReason: "HerdrUp account refresh") { expired in
            if expired { work.cancel() }
            running.wait()
        }
        #endif
        do {
            return try await work.value
        } catch is CancellationError {
            // Out of time before an answer; the stored token still works.
            throw AccountError.unreachable
        }
    }
}
