import Foundation

/// Where the account's refresh token lives. The app backs this with the Keychain (DESIGN
/// §2.5: service `dev.herdr.account`, account `refresh`, after-first-unlock this device only,
/// not synchronizable); tests use memory. A protocol, like `GuestKeyStore`, so HerdrKit stays
/// free of the Security framework and builds on Linux. The access token is never stored.
public protocol AccountTokenStore: Sendable {
    func loadRefreshToken() throws -> String?
    func saveRefreshToken(_ token: String) throws
    /// Succeeds when the token is gone, including when there was none.
    func deleteRefreshToken() throws
}

/// A token store that lives only as long as the process: for tests and screenshots.
public final class InMemoryAccountTokenStore: AccountTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?

    public init(refreshToken: String? = nil) {
        token = refreshToken
    }

    public func loadRefreshToken() throws -> String? {
        lock.lock(); defer { lock.unlock() }
        return token
    }

    public func saveRefreshToken(_ token: String) throws {
        lock.lock(); defer { lock.unlock() }
        self.token = token
    }

    public func deleteRefreshToken() throws {
        lock.lock(); defer { lock.unlock() }
        token = nil
    }
}

/// This device's account session: the tokens, and every authenticated call made with them.
///
/// The refresh token is kept in `AccountTokenStore`, the access token in memory only. A call
/// whose access token is refused (`401 invalid_token`/`token_expired`) refreshes and is
/// retried once. Refresh is single-flight: the service rotates the refresh token at every use
/// and treats a rotated-away token presented again as theft, revoking the whole session
/// (DESIGN §2.5), so concurrent 401s share one refresh and every caller waits for its result.
/// Another process may use the same store (the share extension): each refresh presents the
/// token stored at that moment, and `refreshLock` keeps the two from presenting the same one.
///
/// The service refusing the refresh (a revoked, expired or unknown session; reuse detected)
/// signs out cleanly: the stored token is deleted, the memory cleared, `onSignOut` told why,
/// and callers get `AccountError.signedOut`. A refresh that doesn't reach the service
/// (offline, timeout) keeps the session and throws `AccountError.unreachable`.
public actor AccountSession {
    /// Why the session ended.
    public enum SignOutReason: Equatable, Sendable {
        /// `signOut()`.
        case user
        /// The service refused the refresh token: expired, signed out elsewhere, the device
        /// removed, or the account gone.
        case sessionEnded
        /// The refresh token was presented after it had been rotated away; the service
        /// revoked the whole session (`401 session_revoked`).
        case sessionRevoked
        /// `deleteAccount` succeeded.
        case accountDeleted
    }

    /// Refresh this long before the access token expires, so a call doesn't race the expiry.
    public static let accessExpiryMargin: TimeInterval = 60

    public nonisolated let client: AccountClient
    private let store: AccountTokenStore
    private let refreshLock: AccountRefreshLock?
    private let now: @Sendable () -> Date
    private let onSignOut: (@Sendable (SignOutReason) -> Void)?

    private var loaded = false
    private var refreshToken: String?
    private var accessToken: String?
    private var accessExpiry = Date.distantPast
    private var accountID: String?
    private var refreshing: Task<String, Error>?
    /// Bumped at every sign-in and sign-out, so a refresh that finishes after either doesn't
    /// bring the old session back.
    private var generation = 0

    /// `onSignOut` runs on the session's executor whenever the session ends (hop to the main
    /// actor yourself). The app clears `StatementCache` and the sync state there.
    /// `refreshLock` is nil when no other process uses `store`.
    public init(client: AccountClient = AccountClient(), store: AccountTokenStore,
                refreshLock: AccountRefreshLock?,
                now: @escaping @Sendable () -> Date = { Date() },
                onSignOut: (@Sendable (SignOutReason) -> Void)? = nil) {
        self.client = client
        self.store = store
        self.refreshLock = refreshLock
        self.now = now
        self.onSignOut = onSignOut
    }

    /// Whether this device holds a session. Reads the store the first time only.
    public func isSignedIn() throws -> Bool {
        try loadIfNeeded()
        return refreshToken != nil
    }

    /// The account id, known once this process has signed in or refreshed.
    public var currentAccountID: String? { accountID }

    /// The account id, refreshing first if this process doesn't know it yet.
    public func requireAccountID() async throws -> String {
        if let accountID { return accountID }
        _ = try await refreshed(replacing: accessToken)
        guard let accountID else { throw AccountError.signedOut }
        return accountID
    }

    // MARK: Sign-in and sign-out

    /// The nonce to hand to Apple or Google for `signIn` or `deleteAccount`.
    public func nonce() async throws -> AccountNonce {
        try await client.nonce()
    }

    /// Signs in with a provider's ID token that carries `nonce`, and keeps the session. Any
    /// session this device held before is replaced (sign out first to end it on the service).
    public func signIn(provider: AccountProvider, idToken: String, nonce: String,
                       platform: AccountPlatform) async throws -> AccountSignIn {
        let answer = try await client.signIn(provider: provider, idToken: idToken, nonce: nonce, platform: platform)
        generation += 1
        refreshing = nil
        try adopt(answer.tokens, issuedAt: now())
        return answer
    }

    /// Ends the session on the service when it can be reached, and on this device always.
    public func signOut() async {
        if (try? loadIfNeeded()) != nil, refreshToken != nil {
            try? await authorized { [client] token in try await client.signOut(accessToken: token) }
        }
        end(.user)
    }

    /// `POST /v1/account/delete` with a fresh sign-in of the same account (DESIGN §6.1). On
    /// success the session ends here too (`.accountDeleted`).
    public func deleteAccount(provider: AccountProvider, idToken: String, nonce: String,
                              authorizationCode: String?) async throws -> AccountDeletion {
        let answer = try await authorized { [client] token in
            try await client.deleteAccount(provider: provider, idToken: idToken, nonce: nonce,
                                           authorizationCode: authorizationCode, accessToken: token)
        }
        end(.accountDeleted)
        return answer
    }

    // MARK: Authenticated calls

    /// Runs `call` with a current access token. When the service refuses that token, refreshes
    /// (single-flight) and runs `call` once more with the new one. A second refusal right
    /// after a refresh means the session is gone: it signs out and throws `.signedOut`. Unless
    /// that token was itself replaced meanwhile, which retires it: then it refreshes again.
    public func authorized<T: Sendable>(_ call: @Sendable (String) async throws -> T) async throws -> T {
        var token = try await currentAccessToken()
        var retried = false
        while true {
            do {
                return try await call(token)
            } catch let error as AccountError where error.rejectsAccessToken {
                if retried, try await underRefreshLock({ [token] in try await self.endIfNewest(token) }) {
                    throw AccountError.signedOut
                }
                token = try await refreshed(replacing: token)
                retried = true
            }
        }
    }

    public func account() async throws -> AccountInfo {
        try await authorized { [client] in try await client.account(accessToken: $0) }
    }

    public func devices() async throws -> [AccountDevice] {
        try await authorized { [client] in try await client.devices(accessToken: $0) }
    }

    public func renameDevice(id: String, name: String) async throws -> AccountDevice {
        try await authorized { [client] in try await client.renameDevice(id: id, name: name, accessToken: $0) }
    }

    /// Removes a device. Removing this session's own device (`current`) ends this session on
    /// the service, so it signs out here too as a deliberate user sign-out.
    public func removeDevice(_ device: AccountDevice) async throws {
        try await authorized { [client] in try await client.removeDevice(id: device.id, accessToken: $0) }
        if device.current { end(.user) }
    }

    // MARK: Tokens

    private func loadIfNeeded() throws {
        guard !loaded else { return }
        refreshToken = try store.loadRefreshToken()
        loaded = true
    }

    private func currentAccessToken() async throws -> String {
        if let accessToken, accessExpiry.timeIntervalSince(now()) > Self.accessExpiryMargin {
            return accessToken
        }
        return try await refreshed(replacing: accessToken)
    }

    /// A fresh access token, replacing `stale`. If another caller already replaced it, that
    /// token is used; if a refresh is in flight, its result is awaited; otherwise this caller
    /// starts the one refresh.
    private func refreshed(replacing stale: String?) async throws -> String {
        if let accessToken, accessToken != stale, accessExpiry.timeIntervalSince(now()) > Self.accessExpiryMargin {
            return accessToken
        }
        if let refreshing { return try await refreshing.value }
        try loadIfNeeded()
        guard refreshToken != nil else { throw AccountError.signedOut }
        let started = generation
        let task = Task {
            try await self.underRefreshLock { try await self.performRefresh(generation: started) }
        }
        refreshing = task
        defer { if refreshing == task { refreshing = nil } }
        return try await task.value
    }

    private func underRefreshLock<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        guard let refreshLock else { return try await body() }
        return try await refreshLock.hold(body)
    }

    /// Ends the session when `refused` is its newest access token; false when it was replaced
    /// here or in the other process. Run under the refresh lock: a rotation under way in the
    /// other process retires `refused` before the new refresh token is stored.
    private func endIfNewest(_ refused: String) throws -> Bool {
        guard refused == accessToken, try store.loadRefreshToken() == refreshToken else { return false }
        end(.sessionEnded)
        return true
    }

    private func performRefresh(generation started: Int) async throws -> String {
        // The stored token, not the one in memory: another process may have rotated it since.
        guard generation == started, let presented = try store.loadRefreshToken() else { throw AccountError.signedOut }
        let issuedAt = now()
        let tokens: AccountTokens
        do {
            tokens = try await client.refresh(refreshToken: presented)
        } catch let error as AccountError where error.rejectsRefreshToken {
            // Refused for good: a revoked, expired or unknown session, or reuse detected.
            if generation == started { end(error.code == "session_revoked" ? .sessionRevoked : .sessionEnded) }
            throw AccountError.signedOut
        }
        // Signed out (or in again) while this refresh ran, here or in the other process: its
        // tokens belong to no one.
        guard generation == started, try store.loadRefreshToken() == presented else { throw AccountError.signedOut }
        try adopt(tokens, issuedAt: issuedAt)
        return tokens.accessToken
    }

    /// Keeps a new pair: the refresh token goes to the store first. A store failure keeps the
    /// previous stored token and never adopts the new pair, so the caller gets a retryable error
    /// instead of losing the session immediately. Once the service allows reusing the replaced
    /// refresh token until the new pair is first used (#1523), the next retry recovers cleanly;
    /// on an older service without #1523, the next retry is refused as reuse and ends the session.
    private func adopt(_ tokens: AccountTokens, issuedAt: Date) throws {
        try store.saveRefreshToken(tokens.refreshToken)
        loaded = true
        refreshToken = tokens.refreshToken
        accessToken = tokens.accessToken
        accessExpiry = issuedAt.addingTimeInterval(TimeInterval(tokens.accessExpiresIn))
        accountID = tokens.accountID
    }

    /// Forgets the session on this device. Deleting the stored token is best effort: a token
    /// left behind is refused by the service at its next use, which signs out again.
    private func end(_ reason: SignOutReason) {
        let hadSession = refreshToken != nil || accessToken != nil
        generation += 1
        refreshing = nil
        refreshToken = nil
        accessToken = nil
        accessExpiry = .distantPast
        accountID = nil
        loaded = true
        try? store.deleteRefreshToken()
        if hadSession { onSignOut?(reason) }
    }
}
