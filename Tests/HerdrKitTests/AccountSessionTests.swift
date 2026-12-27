import XCTest
@testable import HerdrKit

final class AccountSessionTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AccountServiceStub.reset()
    }

    override func tearDown() {
        AccountServiceStub.reset()
        super.tearDown()
    }

    /// Serves `/v1/account` behind `authority`.
    private func serveAccount(_ authority: StubAuthority) {
        AccountServiceStub.handler = { request in
            if let refused = authority.handle(request) { return refused }
            switch request.path {
            case "/v1/account": return .json(200, ["account_id": "AccountAAAAAAAAAAAAAAA", "created_ms": 1_700_000_000_000])
            case "/v1/auth/signout": return .noContent
            default: return .error(404, "not_found")
            }
        }
    }

    final class SignOuts: @unchecked Sendable {
        private let lock = NSLock()
        private var _reasons: [AccountSession.SignOutReason] = []
        var reasons: [AccountSession.SignOutReason] { lock.lock(); defer { lock.unlock() }; return _reasons }
        func record(_ reason: AccountSession.SignOutReason) { lock.lock(); _reasons.append(reason); lock.unlock() }
    }

    // MARK: Single-flight refresh

    func testConcurrent401sShareOneRefresh() async throws {
        let authority = StubAuthority(signedIn: true)
        authority.refreshDelay = 0.3
        serveAccount(authority)
        let store = InMemoryAccountTokenStore()
        let session = makeStubSession(store: store)
        AccountServiceStub.handler = { [handler = AccountServiceStub.handler!] request in
            if request.path == "/v1/auth/apple" { return .json(200, StubTokens.pair(0).merging(["created": false]) { $1 }) }
            return handler(request)
        }
        _ = try await session.signIn(provider: .apple, idToken: "id", nonce: "n", platform: .ios)
        // The hour passes: the in-memory access token is now refused, but the session still
        // thinks it is fresh, so every call below goes out with it and gets a 401.
        authority.expireAccess()

        let results = try await withThrowingTaskGroup(of: AccountInfo.self) { group in
            for _ in 0..<12 { group.addTask { try await session.account() } }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        XCTAssertEqual(results.count, 12)
        XCTAssertEqual(authority.refreshes, 1, "concurrent 401s must cause exactly one refresh")
        XCTAssertEqual(AccountServiceStub.requests(to: "/v1/auth/refresh").count, 1)
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(1))
        // Every retry used the one new access token.
        let retries = AccountServiceStub.requests(to: "/v1/account").filter { $0.bearer == StubTokens.access(1) }
        XCTAssertEqual(retries.count, 12)
    }

    func testFirstCallsAfterLaunchShareOneRefresh() async throws {
        // A relaunch: the store holds the refresh token, memory holds no access token.
        let authority = StubAuthority()
        authority.refreshDelay = 0.2
        serveAccount(authority)
        let session = makeStubSession()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = try await session.account() } }
            try await group.waitForAll()
        }

        XCTAssertEqual(authority.refreshes, 1)
        XCTAssertEqual(AccountServiceStub.requests(to: "/v1/account").count, 8, "no call needed a retry")
        let accountID = await session.currentAccountID
        XCTAssertEqual(accountID, "AccountAAAAAAAAAAAAAAA")
    }

    func testReuseRevocationSignsEveryCallerOutWithOneRefresh() async throws {
        let authority = StubAuthority()
        authority.refreshDelay = 0.2
        authority.refreshReply = .error(401, "session_revoked")
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

        let errors = await withTaskGroup(of: Error?.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    do { _ = try await session.account(); return nil } catch { return error }
                }
            }
            return await group.reduce(into: [Error?]()) { $0.append($1) }
        }

        XCTAssertEqual(errors.count, 6)
        for error in errors { XCTAssertEqual(error as? AccountError, .signedOut) }
        XCTAssertEqual(authority.refreshes, 1)
        XCTAssertNil(try store.loadRefreshToken(), "a revoked session leaves no token behind")
        XCTAssertEqual(signOuts.reasons, [.sessionRevoked])
        let signedIn = try await session.isSignedIn()
        XCTAssertFalse(signedIn)
        // Signed out: no further request reaches the service.
        let before = AccountServiceStub.requests.count
        do {
            _ = try await session.account()
            XCTFail("expected signedOut")
        } catch {
            XCTAssertEqual(error as? AccountError, .signedOut)
        }
        XCTAssertEqual(AccountServiceStub.requests.count, before)
    }

    func testRealReuseOfASpentRefreshTokenIsRevocation() async throws {
        // Another process (or a thief) rotated the token this device holds: presenting it again
        // revokes the session on the service, and the device signs out cleanly.
        let authority = StubAuthority()
        serveAccount(authority)
        let thief = AccountServiceStub.client()
        _ = try await thief.refresh(refreshToken: StubTokens.refresh(0))

        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })
        do {
            _ = try await session.account()
            XCTFail("expected signedOut")
        } catch {
            XCTAssertEqual(error as? AccountError, .signedOut)
        }
        XCTAssertEqual(signOuts.reasons, [.sessionRevoked])
        XCTAssertNil(try store.loadRefreshToken())
    }

    // MARK: Two processes, one stored session (the app and its share extension)

    func testTheShareExtensionOpensAnAccountShareAndTheAppStaysSignedIn() async throws {
        let host = FakeHost()
        host.serve = { line in [Data(GuestSessionReuseTests.reply(to: line).utf8 + [0x0a])] }
        let access = GuestAccess(guestID: "g_1", guestName: "guest", machineLabel: "Mac", ownerName: "Owner",
                                 agentName: "agent", agentTarget: "w1-3", endpoint: host.endpoint, acceptedAt: Date(),
                                 accountBound: true)
        let authority = StubAuthority()
        serveAccount(authority)
        AccountServiceStub.handler = { [handler = AccountServiceStub.handler!] request in
            guard request.path == "/v1/statements" else { return handler(request) }
            return authority.handle(request)
                ?? .json(200, ["statements": [["host": host.hostID, "jws": "a.b.c"]], "exp": Int(Date().timeIntervalSince1970) + 600])
        }
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let app = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })
        _ = try await app.account()

        let sheet = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })
        let transport = access.transport(identity: GuestIdentity(privateKey: .init()), statements: StatementCache(session: sheet),
                                         connector: host.connector())
        _ = try await transport.roundTrip(GuestSessionReuseTests.request("1"))
        XCTAssertEqual(host.hellos.first?["account"] as? String, "a.b.c")

        _ = try await app.account()
        XCTAssertEqual(signOuts.reasons, [])
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(3))
    }

    func testTwoProcessesRefreshingAtOnceKeepTheSession() async throws {
        let authority = StubAuthority()
        authority.refreshDelay = 0.2
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: file) }
        let signOuts = SignOuts()
        let sessions = (0..<2).map { _ in
            makeStubSession(store: store, refreshLock: AccountRefreshLock(url: file),
                            onSignOut: { reason in signOuts.record(reason) })
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for session in sessions { group.addTask { _ = try await session.account() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(signOuts.reasons, [])
    }

    func testATokenTheOtherProcessReplacedRightAfterARefreshDoesNotEndTheSession() async throws {
        let authority = StubAuthority()
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        AccountServiceStub.handler = { [handler = AccountServiceStub.handler!] request in
            if request.path == "/v1/account", authority.refreshes == 2 {
                // The other process refreshes between this one's refresh and its retry.
                let body = try! JSONSerialization.data(withJSONObject: ["refresh_token": StubTokens.refresh(2)])
                _ = authority.handle(.init(method: "POST", path: "/v1/auth/refresh", query: [:], authorization: nil, body: body))
                try! store.saveRefreshToken(StubTokens.refresh(3))
            }
            return handler(request)
        }
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })
        _ = try await session.account()
        authority.expireAccess()

        _ = try await session.account()

        XCTAssertEqual(signOuts.reasons, [])
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(4))
    }

    func testARotationInFlightInTheOtherProcessDoesNotEndTheSession() async throws {
        let authority = StubAuthority()
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: file) }
        let signOuts = SignOuts()
        let refreshLock = AccountRefreshLock(url: file)
        let session = makeStubSession(store: store, refreshLock: refreshLock,
                                      onSignOut: { reason in signOuts.record(reason) })
        _ = try await session.account()
        AccountServiceStub.handler = { [handler = AccountServiceStub.handler!] request in
            if request.path == "/v1/account", authority.refreshes == 2 {
                // The service rotates for the other process between this one's refresh and its
                // retry; the answer is stored there a moment after the retry was refused.
                let rotated = DispatchSemaphore(value: 0)
                Task {
                    try await refreshLock.hold {
                        let body = try JSONSerialization.data(withJSONObject: ["refresh_token": StubTokens.refresh(2)])
                        _ = authority.handle(.init(method: "POST", path: "/v1/auth/refresh", query: [:], authorization: nil, body: body))
                        rotated.signal()
                        try await Task.sleep(nanoseconds: 500_000_000)
                        try store.saveRefreshToken(StubTokens.refresh(3))
                    }
                }
                XCTAssertEqual(rotated.wait(timeout: .now() + 5), .success)
            }
            return handler(request)
        }
        authority.expireAccess()

        _ = try await session.account()

        XCTAssertEqual(signOuts.reasons, [])
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(4))
    }

    // MARK: 401 → re-auth

    func test401RefreshesAndRetriesOnce() async throws {
        let authority = StubAuthority(signedIn: true)
        serveAccount(authority)
        let store = InMemoryAccountTokenStore()
        let session = makeStubSession(store: store)
        AccountServiceStub.handler = { [handler = AccountServiceStub.handler!] request in
            if request.path == "/v1/auth/google" {
                return .json(200, StubTokens.pair(0).merging(["created": true, "display_hint": "a@example.com"]) { $1 })
            }
            return handler(request)
        }
        let signIn = try await session.signIn(provider: .google, idToken: "id", nonce: "n", platform: .ipados)
        XCTAssertTrue(signIn.created)
        XCTAssertEqual(signIn.displayHint, "a@example.com")
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(0))
        authority.expireAccess()

        let account = try await session.account()

        XCTAssertEqual(account.accountID, "AccountAAAAAAAAAAAAAAA")
        XCTAssertEqual(AccountServiceStub.requests.map(\.path),
                       ["/v1/auth/google", "/v1/account", "/v1/auth/refresh", "/v1/account"])
        XCTAssertEqual(AccountServiceStub.requests(to: "/v1/auth/refresh").first?.json["refresh_token"] as? String,
                       StubTokens.refresh(0))
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(1), "the rotated token is kept")
    }

    func testRefusedRefreshSignsOutForReauth() async throws {
        let authority = StubAuthority()
        authority.refreshReply = .error(401, "invalid_token")
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

        do {
            _ = try await session.account()
            XCTFail("expected signedOut")
        } catch {
            XCTAssertEqual(error as? AccountError, .signedOut)
        }
        XCTAssertEqual(signOuts.reasons, [.sessionEnded])
        XCTAssertNil(try store.loadRefreshToken())
        let signedIn = try await session.isSignedIn()
        XCTAssertFalse(signedIn, "the app shows sign-in again")
    }

    func testA401RightAfterARefreshSignsOut() async throws {
        // The device was removed: the refresh still answers (a race), but the session is gone.
        let authority = StubAuthority()
        let signOuts = SignOuts()
        AccountServiceStub.handler = { request in
            if request.path == "/v1/auth/refresh" { return authority.handle(request)! }
            return .error(401, "invalid_token")
        }
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: file) }
        let session = makeStubSession(store: store, refreshLock: AccountRefreshLock(url: file),
                                      onSignOut: { reason in signOuts.record(reason) })
        // Give it an access token first.
        _ = try? await session.requireAccountID()

        do {
            _ = try await session.devices()
            XCTFail("expected signedOut")
        } catch {
            XCTAssertEqual(error as? AccountError, .signedOut)
        }
        XCTAssertEqual(signOuts.reasons, [.sessionEnded])
        XCTAssertNil(try store.loadRefreshToken())
    }

    func testUnreachableRefreshKeepsTheSession() async throws {
        AccountServiceStub.handler = nil
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

        do {
            _ = try await session.account()
            XCTFail("expected unreachable")
        } catch {
            XCTAssertEqual(error as? AccountError, .unreachable)
        }
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(0))
        XCTAssertEqual(signOuts.reasons, [])

        // Back online: the same token still works.
        let authority = StubAuthority()
        serveAccount(authority)
        _ = try await session.account()
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(1))
    }

    func testRateLimitedRefreshKeepsTheSession() async throws {
        let authority = StubAuthority()
        authority.refreshReply = .error(429, "rate_limited")
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let session = makeStubSession(store: store)

        do {
            _ = try await session.account()
            XCTFail("expected the refusal")
        } catch {
            XCTAssertEqual((error as? AccountError)?.code, "rate_limited")
        }
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(0))
    }

    func testProxyAndNonFinal4xxRefreshRepliesKeepTheSession() async throws {
        let cases: [(status: Int, body: String, expectedCode: String)] = [
            (403, "<html>Blocked by corporate proxy</html>", ""),
            (404, "<html>Not found</html>", ""),
            (408, "", ""),
            (401, "<html>Captive portal login</html>", ""),
            (401, #"{"error":"proxy_auth_required"}"#, "proxy_auth_required"),
            (400, #"{"error":"bad_request"}"#, "bad_request"),
        ]
        for testCase in cases {
            AccountServiceStub.reset()
            let authority = StubAuthority()
            authority.refreshReply = AccountServiceStub.Reply(status: testCase.status, body: testCase.body)
            serveAccount(authority)
            let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
            let signOuts = SignOuts()
            let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

            do {
                _ = try await session.account()
                XCTFail("expected retryable refusal for HTTP \(testCase.status)")
            } catch let error as AccountError {
                XCTAssertNotEqual(error, .signedOut, "HTTP \(testCase.status) (\(testCase.expectedCode)) must not sign out")
                if case .refused(let status, let code, _, _, _) = error {
                    XCTAssertEqual(status, testCase.status)
                    XCTAssertEqual(code, testCase.expectedCode)
                } else {
                    XCTFail("expected .refused for HTTP \(testCase.status), got \(error)")
                }
            }
            XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(0),
                           "HTTP \(testCase.status) must keep the stored refresh token")
            XCTAssertEqual(signOuts.reasons, [], "HTTP \(testCase.status) must not trigger onSignOut")
            let signedIn = try await session.isSignedIn()
            XCTAssertTrue(signedIn, "HTTP \(testCase.status) must keep the session signed in")

            // Once the proxy/network clears, the preserved token refreshes normally.
            authority.refreshReply = nil
            _ = try await session.account()
            XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(1))
        }
    }

    func testTokenExpiredRefreshRefusalSignsOut() async throws {
        let authority = StubAuthority()
        authority.refreshReply = .error(401, "token_expired")
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

        do {
            _ = try await session.account()
            XCTFail("expected signedOut")
        } catch {
            XCTAssertEqual(error as? AccountError, .signedOut)
        }
        XCTAssertEqual(signOuts.reasons, [.sessionEnded])
        XCTAssertNil(try store.loadRefreshToken())
    }

    func testKeychainWriteFailureDuringRefreshKeepsOldTokenAndSession() async throws {
        struct KeychainLockedError: Error, Equatable {}
        final class FlakySaveTokenStore: AccountTokenStore, @unchecked Sendable {
            private let lock = NSLock()
            private var token: String?
            var failSave = true

            init(refreshToken: String?) { token = refreshToken }

            func loadRefreshToken() throws -> String? {
                lock.lock(); defer { lock.unlock() }
                return token
            }

            func saveRefreshToken(_ token: String) throws {
                lock.lock(); defer { lock.unlock() }
                if failSave { throw KeychainLockedError() }
                self.token = token
            }

            func deleteRefreshToken() throws {
                lock.lock(); defer { lock.unlock() }
                token = nil
            }
        }

        let store = FlakySaveTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        var refreshCalls = 0
        AccountServiceStub.handler = { request in
            switch request.path {
            case "/v1/auth/refresh":
                refreshCalls += 1
                // Service accepts the old refresh token again while the previous pair was never used.
                if request.json["refresh_token"] as? String == StubTokens.refresh(0) {
                    return .json(200, StubTokens.pair(refreshCalls))
                }
                return .error(401, "invalid_token")
            case "/v1/account":
                return .json(200, ["account_id": "AccountAAAAAAAAAAAAAAA", "created_ms": 1_700_000_000_000])
            default:
                return .error(404, "not_found")
            }
        }
        let session = AccountSession(client: AccountServiceStub.client(), store: store, refreshLock: nil,
                                     onSignOut: { reason in signOuts.record(reason) })

        do {
            _ = try await session.account()
            XCTFail("expected Keychain write failure")
        } catch {
            XCTAssertEqual(error as? KeychainLockedError, KeychainLockedError())
        }
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(0), "old refresh token must stay in store")
        XCTAssertEqual(signOuts.reasons, [], "Keychain write failure must not sign out")
        let signedIn = try await session.isSignedIn()
        XCTAssertTrue(signedIn)
        let accountID = await session.currentAccountID
        XCTAssertNil(accountID, "failed adopt must not install the new pair in memory")

        // Once Keychain writes succeed again, the preserved old token retries and succeeds.
        store.failSave = false
        let info = try await session.account()
        XCTAssertEqual(info.accountID, "AccountAAAAAAAAAAAAAAA")
        XCTAssertEqual(try store.loadRefreshToken(), StubTokens.refresh(2))
    }

    func testAccessTokenIsRefreshedBeforeItExpires() async throws {
        let authority = StubAuthority()
        serveAccount(authority)
        let clock = AccountTestClock()
        let session = makeStubSession(clock: clock)

        _ = try await session.account()
        clock.advance(3600 - AccountSession.accessExpiryMargin - 5)
        _ = try await session.account()
        XCTAssertEqual(authority.refreshes, 1, "still fresh")
        clock.advance(10)
        _ = try await session.account()
        XCTAssertEqual(authority.refreshes, 2, "inside the margin: refreshed before use, no 401")
        XCTAssertEqual(AccountServiceStub.requests(to: "/v1/account").count, 3)
    }

    // MARK: Sign-out and deletion

    func testSignOutEndsTheSessionThereAndHere() async throws {
        let authority = StubAuthority()
        serveAccount(authority)
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

        await session.signOut()

        let signout = try XCTUnwrap(AccountServiceStub.requests(to: "/v1/auth/signout").first)
        XCTAssertEqual(signout.method, "POST")
        XCTAssertEqual(signout.bearer, StubTokens.access(1))
        XCTAssertNil(try store.loadRefreshToken())
        XCTAssertEqual(signOuts.reasons, [.user])
    }

    func testSignOutOfflineStillSignsOutHere() async throws {
        AccountServiceStub.handler = nil
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let session = makeStubSession(store: store)
        await session.signOut()
        XCTAssertNil(try store.loadRefreshToken())
    }

    func testDeleteAccountSendsTheFreshSignInAndSignsOut() async throws {
        let authority = StubAuthority()
        AccountServiceStub.handler = { request in
            if let refused = authority.handle(request) { return refused }
            return .json(200, ["deleted": true, "manual_revoke": true])
        }
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })

        let answer = try await session.deleteAccount(provider: .apple, idToken: "fresh-id", nonce: "fresh-nonce",
                                                     authorizationCode: "code")

        XCTAssertTrue(answer.manualRevoke)
        let request = try XCTUnwrap(AccountServiceStub.requests(to: "/v1/account/delete").first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.json as? [String: String],
                       ["provider": "apple", "id_token": "fresh-id", "nonce": "fresh-nonce", "authorization_code": "code"])
        XCTAssertNil(try store.loadRefreshToken())
        XCTAssertEqual(signOuts.reasons, [.accountDeleted])
    }

    func testRemovingThisDeviceSignsOut() async throws {
        let authority = StubAuthority()
        AccountServiceStub.handler = { request in
            if let refused = authority.handle(request) { return refused }
            return .noContent
        }
        let store = InMemoryAccountTokenStore(refreshToken: StubTokens.refresh(0))
        let signOuts = SignOuts()
        let session = makeStubSession(store: store, onSignOut: { reason in signOuts.record(reason) })
        let current = try JSONDecoder().decode(AccountDevice.self, from: Data("""
            {"id":"DeviceAAAAAAAAAAAAAAAA","name":"iPhone","platform":"ios","device_pub":"x","created_ms":1,"current":true}
            """.utf8))

        try await session.removeDevice(current)

        XCTAssertEqual(AccountServiceStub.requests.last?.method, "DELETE")
        XCTAssertEqual(AccountServiceStub.requests.last?.path, "/v1/devices/DeviceAAAAAAAAAAAAAAAA")
        XCTAssertNil(try store.loadRefreshToken())
        XCTAssertEqual(signOuts.reasons, [.user], "removing this device yourself is a deliberate sign-out")
    }
}
