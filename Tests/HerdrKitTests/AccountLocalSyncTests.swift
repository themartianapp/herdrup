import XCTest
@testable import HerdrKit

/// `AccountLocalSync` over an in-memory stand-in for the app's stores and `FakeSyncService`:
/// the auth kind follows the secret actually on the device (#776 review F1), and an edit made
/// while a sync waits on the network survives and is pushed by the next round (F2).
@MainActor
final class AccountLocalSyncTests: XCTestCase {
    private var service: FakeSyncService!
    private let delay = PullDelay()

    private let accountID = UUID(uuidString: "6f1d2c3b-0a4e-4c55-9f61-2b7d8e9a0c11")!
    private let localID = UUID(uuidString: "11111111-0000-4000-8000-00000000000a")!

    /// How long `GET /v1/sync` answers take: a pull "held on the network".
    final class PullDelay: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 0
        var value: TimeInterval {
            get { lock.lock(); defer { lock.unlock() }; return seconds }
            set { lock.lock(); seconds = newValue; lock.unlock() }
        }
    }

    private var pullDelay: TimeInterval {
        get { delay.value }
        set { delay.value = newValue }
    }

    override func setUp() async throws {
        try await super.setUp()
        AccountServiceStub.reset()
        service = FakeSyncService()
        let service = service!
        let delay = delay
        delay.value = 0
        AccountServiceStub.handler = { request in
            var reply = service.handle(request)
            if request.method == "GET", request.path == "/v1/sync" { reply.delay = delay.value }
            return reply
        }
    }

    override func tearDown() async throws {
        AccountServiceStub.reset()
        try await super.tearDown()
    }

    private func engine() throws -> SyncEngine {
        try SyncEngine(session: makeStubSession(), store: InMemorySyncStateStore())
    }

    private func accountHost(_ id: UUID, host: String = "fleet-hel1", nickname: String = "fleet-hel1",
                             authKind: String?) {
        var body: [String: Any] = ["host": host, "username": "jerry", "nickname": nickname]
        if let authKind { body["auth_kind"] = authKind }
        service.write("hosts", id.uuidString.lowercased(), body: body)
    }

    private func serverAuthKind(_ id: UUID) -> String? {
        service.body("hosts", id.uuidString.lowercased())?["auth_kind"] as? String
    }

    // MARK: F1: a secret stays reachable

    func testAPasswordMachineAdoptingAKeyItemKeepsItsPassword() async throws {
        accountHost(accountID, authKind: "key")
        let store = FakeLocalStore(machines: [
            LocalMachine(id: localID, address: "FLEET-HEL1", username: "jerry", nickname: "fleet", authKind: .password),
        ], passwords: [localID])
        _ = try await AccountLocalSync(engine: engine(), store: store).run()

        let machine = try XCTUnwrap(store.machines.first)
        XCTAssertEqual(machine.id, accountID, "the account's id wins")
        XCTAssertEqual(machine.authKind, .password, "the kind whose store holds the secret stays")
        XCTAssertTrue(store.hasSecret(machine.id, kind: machine.authKind), "the password is still found")
        XCTAssertEqual(serverAuthKind(accountID), "password", "the local kind is pushed back as the newer value")
    }

    func testAPasswordMachineAdoptingAnItemWithoutAuthKindKeepsItsPassword() async throws {
        accountHost(accountID, authKind: nil)
        let store = FakeLocalStore(machines: [
            LocalMachine(id: localID, address: "fleet-hel1", username: "jerry", nickname: nil, authKind: .password),
        ], passwords: [localID])
        _ = try await AccountLocalSync(engine: engine(), store: store).run()

        let machine = try XCTUnwrap(store.machines.first)
        XCTAssertEqual(machine.id, accountID)
        XCTAssertEqual(machine.authKind, .password)
        XCTAssertTrue(store.hasSecret(machine.id, kind: machine.authKind))
        XCTAssertEqual(serverAuthKind(accountID), "password")
    }

    func testAnIDMatchOnTheFirstSyncAfterSignOutKeepsThePassword() async throws {
        // Signed out and in again: the sync state is gone, the machine kept the account's id.
        accountHost(accountID, authKind: "key")
        let store = FakeLocalStore(machines: [
            LocalMachine(id: accountID, address: "fleet-hel1", username: "jerry", nickname: "fleet-hel1", authKind: .password),
        ], passwords: [accountID])
        _ = try await AccountLocalSync(engine: engine(), store: store).run()

        let machine = try XCTUnwrap(store.machines.first)
        XCTAssertEqual(machine.authKind, .password)
        XCTAssertTrue(store.hasSecret(machine.id, kind: machine.authKind))
        XCTAssertEqual(serverAuthKind(accountID), "password")
    }

    func testTheAccountsKindWinsWhenItsSecretIsHere() async throws {
        accountHost(accountID, authKind: "key")
        let store = FakeLocalStore(machines: [
            LocalMachine(id: accountID, address: "fleet-hel1", username: "jerry", nickname: "fleet-hel1", authKind: .password),
        ], keys: [accountID], passwords: [accountID])
        _ = try await AccountLocalSync(engine: engine(), store: store).run()
        XCTAssertEqual(store.machines.first?.authKind, .key)
        XCTAssertEqual(serverAuthKind(accountID), "key")
    }

    func testAuthKindRule() {
        XCTAssertEqual(SyncHostMerge.authKind(account: .key, local: .key, hasSecret: { _ in false }).kind, .key)
        let kept = SyncHostMerge.authKind(account: nil, local: .password, hasSecret: { $0 == .password })
        XCTAssertEqual(kept.kind, .password)
        XCTAssertTrue(kept.pushBack)
        let none = SyncHostMerge.authKind(account: .password, local: .key, hasSecret: { _ in false })
        XCTAssertEqual(none.kind, .password, "no secret here at all: the account's kind")
        XCTAssertFalse(none.pushBack)
    }

    // MARK: F2: an edit during a sync survives

    func testAnEditMadeWhileSyncWaitsOnTheNetworkSurvivesAndIsPushedNext() async throws {
        accountHost(accountID, nickname: "fleet-hel1", authKind: "key")
        let store = FakeLocalStore(machines: [], keys: [])
        let engine = try engine()
        let sync = AccountLocalSync(engine: engine, store: store)
        _ = try await sync.run()
        XCTAssertEqual(store.machines.map(\.nickname), ["fleet-hel1"], "the first sync brought the machine")

        // Another device renames it; this device's next pull is slow, and the person renames
        // the machine here while it waits.
        accountHost(accountID, nickname: "from the other phone", authKind: "key")
        pullDelay = 0.8
        let loop = AccountSyncLoop { _ = try? await sync.run() }
        loop.request()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(loop.isRunning, "the sync is still waiting on the pull")
        var edited = try XCTUnwrap(store.machines.first)
        edited.nickname = "my edit"
        store.putMachine(edited)
        loop.request()
        await loop.waitUntilIdle()

        XCTAssertEqual(store.machines.first?.nickname, "my edit", "the merge left the edit alone")
        XCTAssertEqual(service.body("hosts", accountID.uuidString.lowercased())?["nickname"] as? String, "my edit",
                       "the follow-up round pushed it")
    }

    func testAMachineDeletedDuringASyncIsDeletedOnTheAccountNext() async throws {
        accountHost(accountID, authKind: "key")
        let store = FakeLocalStore(machines: [], keys: [])
        let sync = try AccountLocalSync(engine: engine(), store: store)
        _ = try await sync.run()
        XCTAssertEqual(store.machines.count, 1)

        pullDelay = 0.8
        let loop = AccountSyncLoop { _ = try? await sync.run() }
        loop.request()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(store.removeMachine(accountID))
        loop.request()
        await loop.waitUntilIdle()

        XCTAssertTrue(store.machines.isEmpty, "the delete isn't undone by the merge")
        XCTAssertNil(service.body("hosts", accountID.uuidString.lowercased()), "the next round deleted it on the account")
    }

    func testARequestDuringARunRunsOneMoreRound() async {
        var rounds = 0
        var loop: AccountSyncLoop!
        loop = AccountSyncLoop {
            rounds += 1
            if rounds == 1 {
                loop.request()
                loop.request()
            }
        }
        loop.request()
        await loop.waitUntilIdle()
        XCTAssertEqual(rounds, 2, "requests during a run fold into one more round")
    }

    // MARK: Voice settings sync

    func testVoiceSettingsSyncRoundTripAndFreshDeviceAdoption() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)

        // Fresh iPad signs in FIRST with no explicit voice settings set yet: must NOT push defaults.
        let freshPad = FakeLocalStore(machines: [])
        let padEngine = try engine()
        let padSync = AccountLocalSync(engine: padEngine, store: freshPad, syncedSettingKeys: voiceKeys)
        _ = try await padSync.run()
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.engine), "fresh device never pushes unset defaults")
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.openRouterModel))
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.dictionary))

        // Configured iPhone signs in SECOND and pushes its non-secret voice preferences.
        let phone = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.openRouter.rawValue),
            SyncVoiceSettingKey.openRouterModel: .string("google/gemini-3.8-flash"),
            SyncVoiceSettingKey.dictionary: .string("herdr-app, gitmoot\nTestFlight"),
        ])
        let phoneEngine = try engine()
        let phoneSync = AccountLocalSync(engine: phoneEngine, store: phone, syncedSettingKeys: voiceKeys)
        _ = try await phoneSync.run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.openRouterModel)?["value"] as? String, "google/gemini-3.8-flash")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "herdr-app, gitmoot\nTestFlight")

        // iPad syncs next and adopts iPhone's OpenRouter engine, model, and dictionary.
        let padSummary = try await padSync.run()
        XCTAssertEqual(padSummary.settingsChanged, 3)
        XCTAssertEqual(freshPad.settings[SyncVoiceSettingKey.engine], .string("openrouter"))
        XCTAssertEqual(freshPad.settings[SyncVoiceSettingKey.openRouterModel], .string("google/gemini-3.8-flash"))
        XCTAssertEqual(freshPad.settings[SyncVoiceSettingKey.dictionary], .string("herdr-app, gitmoot\nTestFlight"))

        // Even while iPad has no API key yet (hasAPIKey == false), resolving keeps engine == .openRouter
        // and a subsequent sync NEVER clobbers voice.engine back to on_device on the server.
        let padConfig = VoiceConfiguration.resolve(
            engineRaw: freshPad.stringSetting(SyncVoiceSettingKey.engine),
            modelRaw: freshPad.stringSetting(SyncVoiceSettingKey.openRouterModel),
            dictionaryRaw: freshPad.stringSetting(SyncVoiceSettingKey.dictionary),
            hasAPIKey: false
        )
        XCTAssertEqual(padConfig.engine, .openRouter)
        XCTAssertEqual(padConfig.summaryLabel, "Needs key")
        _ = try await padSync.run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")

        // Explicit edit on iPad (clearing dictionary and switching back to on_device) propagates to iPhone.
        freshPad.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.onDevice.rawValue))
        freshPad.setSetting(SyncVoiceSettingKey.dictionary, value: .string(""))
        _ = try await padSync.run()
        let phoneUpdate = try await phoneSync.run()
        XCTAssertEqual(phoneUpdate.settingsChanged, 2)
        XCTAssertEqual(phone.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertEqual(phone.settings[SyncVoiceSettingKey.dictionary], .string(""))
    }

    func testVoiceSettingsStayDisabledWhenFeatureGateIsOffIncludingSubsequentEngineSync() async throws {
        // Live AccountService v0.6.0 does not advertise `voice_settings`: syncedSettingKeys is empty.
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.openRouter.rawValue),
            SyncVoiceSettingKey.openRouterModel: .string("google/gemini-3.8-flash"),
            SyncVoiceSettingKey.dictionary: .string("herdr-app"),
        ])
        let eng = try engine()
        // Even a previously queued voice setting write must stay queued and NOT be pushed while the gate is off,
        // including when another caller subsequently invokes engine.sync().
        try await eng.stage(.upsert(.setting(SyncVoiceSettingKey.engine), .setting(.string("openrouter"))))
        let summary = try await AccountLocalSync(engine: eng, store: store, syncedSettingKeys: []).run()
        XCTAssertTrue(summary.rejected.isEmpty)
        // A subsequent full sync with a share must still respect the gate.
        let hostID = "HostAAAAAAAAAAAAAAAAAA", guestID = "GuestAAAAAAAAAAAAAAAAA"
        let nodePub = String(repeating: "N", count: 43)
        try await eng.stage(.upsert(.share(hostID: hostID, guestID: guestID), .share(SyncShare(
            relay: "https://guest.herdrup.app", hostID: hostID, nodePub: nodePub, guestID: guestID))))
        _ = try await eng.sync()
        XCTAssertNotNil(service.body("shares", "\(hostID)/\(guestID)"), "share sync still succeeds")
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.engine), "voice setting must not leak through share sync")
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.openRouterModel))
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.dictionary))
        let pendingWhileOff = await eng.currentState.pending
        XCTAssertEqual(pendingWhileOff.count, 1, "disabled setting write stays queued until support is confirmed")

        // Once the service advertises voice_settings, the retained queued write and remaining settings flush.
        _ = try await AccountLocalSync(engine: eng, store: store, syncedSettingKeys: Set(SyncVoiceSettingKey.all)).run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.openRouterModel)?["value"] as? String, "google/gemini-3.8-flash")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "herdr-app")
    }

    private final class PullBarrier: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = false
        private var didArrive = false
        private var arrivalContinuation: CheckedContinuation<Bool, Never>?
        private var releaseTimedOut = false
        private let release = DispatchSemaphore(value: 0)

        var didReleaseTimeOut: Bool {
            lock.lock(); defer { lock.unlock() }
            return releaseTimedOut
        }

        func arm() {
            lock.lock()
            armed = true
            didArrive = false
            releaseTimedOut = false
            lock.unlock()
        }

        func waitIfArmed() {
            lock.lock()
            let shouldWait = armed
            armed = false
            var cont: CheckedContinuation<Bool, Never>?
            if shouldWait {
                didArrive = true
                cont = arrivalContinuation
                arrivalContinuation = nil
            }
            lock.unlock()
            guard shouldWait else { return }
            cont?.resume(returning: true)
            if release.wait(timeout: .now() + 5) == .timedOut {
                lock.lock(); releaseTimedOut = true; lock.unlock()
            }
        }

        func waitUntilArrived(timeoutSeconds: Double = 5) async -> Bool {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if didArrive {
                    lock.unlock()
                    cont.resume(returning: true)
                    return
                }
                arrivalContinuation = cont
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let pending = self.arrivalContinuation
                    self.arrivalContinuation = nil
                    self.lock.unlock()
                    pending?.resume(returning: false)
                }
            }
        }

        func signalRelease() { release.signal() }
    }

    func testVoiceSettingsEditedDuringSyncSurviveAndPushNext() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        service.write("settings", SyncVoiceSettingKey.dictionary, body: ["value": "initial"])
        let store = FakeLocalStore(machines: [])
        let sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: voiceKeys)
        _ = try await sync.run()
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.dictionary], .string("initial"))

        // Hold the next GET /v1/sync deterministically on a bounded barrier until we make the local edit.
        let barrier = PullBarrier()
        let service = self.service!
        AccountServiceStub.handler = { request in
            if request.method == "GET", request.path == "/v1/sync" {
                barrier.waitIfArmed()
            }
            return service.handle(request)
        }
        service.write("settings", SyncVoiceSettingKey.dictionary, body: ["value": "from-other-device"])
        barrier.arm()

        var syncErrors: [Error] = []
        let loop = AccountSyncLoop {
            do {
                _ = try await sync.run()
            } catch {
                syncErrors.append(error)
            }
        }
        loop.request()
        let arrived = await barrier.waitUntilArrived(timeoutSeconds: 5)
        XCTAssertTrue(arrived, "expected GET /v1/sync pull to arrive before timeout")
        store.setSetting(SyncVoiceSettingKey.dictionary, value: .string("my-local-vocab"))
        loop.request()
        barrier.signalRelease()
        await loop.waitUntilIdle()

        XCTAssertFalse(barrier.didReleaseTimeOut, "held pull request timed out before release")
        XCTAssertTrue(syncErrors.isEmpty, "sync rounds should not fail: \(syncErrors)")
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.dictionary], .string("my-local-vocab"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "my-local-vocab")
    }

    func testVoiceDictionaryFirstPullRefusalAndExplicitOnDeviceChoiceArePreserved() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        // Server already holds OpenRouter and a remote dictionary.
        service.write("settings", SyncVoiceSettingKey.engine, body: ["value": "openrouter"])
        service.write("settings", SyncVoiceSettingKey.dictionary, body: ["value": "server-dict"])

        // Local device has an explicit On-device choice AND an oversize (8200-byte) dictionary on first pull.
        let oversize = String(repeating: "é", count: 4100)
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.onDevice.rawValue),
            SyncVoiceSettingKey.dictionary: .string(oversize),
        ])
        let eng = try engine()
        let sync = AccountLocalSync(engine: eng, store: store, syncedSettingKeys: voiceKeys)
        let summary = try await sync.run()

        // First pull must NOT silently overwrite explicit on_device with openrouter OR overwrite the refused dictionary.
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")
        XCTAssertEqual(summary.rejected.count, 1)
        XCTAssertTrue(summary.rejected[0].contains("Voice dictionary"))
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.dictionary], .string(oversize))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "server-dict")

        // Embedded OpenRouter credential is also refused without leaving the device.
        store.setSetting(
            SyncVoiceSettingKey.dictionary,
            value: .string("herdr-app, prefix_sk-or-v1-\(String(repeating: "a", count: 64))_suffix")
        )
        let secretSummary = try await sync.run()
        XCTAssertEqual(secretSummary.rejected.count, 1)
        XCTAssertTrue(secretSummary.rejected[0].contains("Voice dictionary"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "server-dict")
    }

    func testVoiceReEnableHonorsRemoteChangesAndTombstonesPulledWhileDisabled() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.openRouter.rawValue),
            SyncVoiceSettingKey.dictionary: .string("initial"),
        ])
        let eng = try engine()
        let enabledSync = AccountLocalSync(engine: eng, store: store, syncedSettingKeys: voiceKeys)
        _ = try await enabledSync.run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "initial")

        // While voice sync is disabled, another device switches engine to on_device and deletes voice.dictionary.
        service.write("settings", SyncVoiceSettingKey.engine, body: ["value": "on_device"])
        service.write("settings", SyncVoiceSettingKey.dictionary, body: nil)
        let disabledSync = AccountLocalSync(engine: eng, store: store, syncedSettingKeys: [])
        _ = try await disabledSync.run()
        // Disabled run pulled into engine mirror without touching local voice settings.
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("openrouter"))
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.dictionary], .string("initial"))

        // Re-enabling voice sync must adopt the remote on_device switch AND honor the delayed tombstone
        // without republishing stale local values.
        let reEnabledSummary = try await enabledSync.run()
        XCTAssertEqual(reEnabledSummary.settingsChanged, 2)
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertNil(store.settings[SyncVoiceSettingKey.dictionary])
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.dictionary))

        // A new local edit made after the tombstone recreates the setting on the server.
        store.setSetting(SyncVoiceSettingKey.dictionary, value: .string("recreated-vocab"))
        _ = try await enabledSync.run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "recreated-vocab")
    }

    func testRevertingToBaselineCancelsQueuedSettingWriteAfterQuotaFailure() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.onDevice.rawValue),
        ])
        let eng = try engine()
        let sync = AccountLocalSync(engine: eng, store: store, syncedSettingKeys: voiceKeys)
        _ = try await sync.run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")

        // Switch to OpenRouter while server refuses pushes with 403 quota -> write stays queued in pending.
        store.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.openRouter.rawValue))
        service.pushRefusal = { _ in .error(403, "quota") }
        let quotaSummary = try await sync.run()
        XCTAssertTrue(quotaSummary.overQuota)
        let pendingCount = await eng.currentState.pending.count
        XCTAssertEqual(pendingCount, 1)

        // User reverts back to On-device before quota recovers: next sync must unstage the stale OpenRouter write.
        store.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.onDevice.rawValue))
        service.pushRefusal = nil
        _ = try await sync.run()
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")
    }

    func testSigningBackInAdoptsNewerAccountSettingInsteadOfRepublishingRetainedValue() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.openRouter.rawValue),
        ])
        let eng1 = try engine()
        _ = try await AccountLocalSync(engine: eng1, store: store, syncedSettingKeys: voiceKeys).run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")

        // User signs out: local setting stays, baseline moves to retainedSyncedSettings (as SavedStoresAccountLocal.forget does).
        store.simulateSignOut()
        // While signed out, another device switches the account to On-device.
        service.write("settings", SyncVoiceSettingKey.engine, body: ["value": "on_device"])

        // User signs back in with a fresh SyncEngine without touching local voice settings -> adopts On-device!
        let eng2 = try engine()
        let reconnectSummary = try await AccountLocalSync(engine: eng2, store: store, syncedSettingKeys: voiceKeys).run()
        XCTAssertEqual(reconnectSummary.settingsChanged, 1)
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")

        // Signing out and reconnecting to an explicit tombstone clears the retained local value.
        store.simulateSignOut()
        service.write("settings", SyncVoiceSettingKey.engine, body: nil)
        let engExplicitTombstone = try engine()
        let tombstoneSummary = try await AccountLocalSync(engine: engExplicitTombstone, store: store, syncedSettingKeys: voiceKeys).run()
        XCTAssertEqual(tombstoneSummary.settingsChanged, 1)
        XCTAssertNil(store.settings[SyncVoiceSettingKey.engine], "explicit tombstone on reconnect clears retained value")
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.engine))

        // Signing out and reconnecting after a pruned tombstone does NOT resurrect the retained value onto the server.
        store.setSetting(SyncVoiceSettingKey.engine, value: .string("openrouter"))
        store.syncedSettingsBaseline = [SyncVoiceSettingKey.engine: .string("openrouter")]
        store.simulateSignOut()
        service.pruneTombstones()
        let eng3 = try engine()
        _ = try await AccountLocalSync(engine: eng3, store: store, syncedSettingKeys: voiceKeys).run()
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.engine), "pruned tombstone must not be resurrected by retained value")
    }

    func testRevertingToBaselineDuringInFlightPushStillPushesRevertNext() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.onDevice.rawValue),
        ])
        let eng = try engine()
        let sync = AccountLocalSync(engine: eng, store: store, syncedSettingKeys: voiceKeys)
        _ = try await sync.run()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")

        // Switch to OpenRouter; let POST commit OpenRouter, hold the following GET while user reverts to On-device.
        store.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.openRouter.rawValue))
        let barrier = PullBarrier()
        let service = self.service!
        AccountServiceStub.handler = { request in
            if request.method == "GET", request.path == "/v1/sync" {
                barrier.waitIfArmed()
            }
            return service.handle(request)
        }
        barrier.arm()

        var syncErrors: [Error] = []
        let loop = AccountSyncLoop {
            do { _ = try await sync.run() } catch { syncErrors.append(error) }
        }
        loop.request()
        let arrived = await barrier.waitUntilArrived(timeoutSeconds: 5)
        XCTAssertTrue(arrived)
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter", "POST already landed")
        // User reverts back to On-device while GET is held.
        store.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.onDevice.rawValue))
        loop.request()
        barrier.signalRelease()
        await loop.waitUntilIdle()

        XCTAssertFalse(barrier.didReleaseTimeOut)
        XCTAssertTrue(syncErrors.isEmpty, "sync rounds should not fail: \(syncErrors)")
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")

        // Also test when GET fails (503) after POST already committed OpenRouter while user reverted to On-device.
        store.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.openRouter.rawValue))
        let failBarrier = PullBarrier()
        let failOnce = PullDelay() // non-zero means fail next GET with 503
        failOnce.value = 1
        AccountServiceStub.handler = { request in
            if request.method == "GET", request.path == "/v1/sync" {
                failBarrier.waitIfArmed()
                if failOnce.value > 0 {
                    failOnce.value = 0
                    return .error(503, "unavailable")
                }
            }
            return service.handle(request)
        }
        failBarrier.arm()
        let failTask = Task { try await sync.run() }
        let failArrived = await failBarrier.waitUntilArrived(timeoutSeconds: 5)
        XCTAssertTrue(failArrived)
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter", "POST already landed before 503")
        store.setSetting(SyncVoiceSettingKey.engine, value: .string(VoiceEngine.onDevice.rawValue))
        failBarrier.signalRelease()
        do {
            _ = try await failTask.value
            XCTFail("expected 503 pull failure")
        } catch {
            // Expected 503 from GET; committed POST baseline must still have been recorded.
        }
        XCTAssertFalse(failBarrier.didReleaseTimeOut)
        // Next successful round must push the newer On-device choice instead of restoring OpenRouter.
        _ = try await sync.run()
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.engine], .string("on_device"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "on_device")
    }

    /// Runs `sync` with its push failing: `landing` applies it to the account first, as when only
    /// the answer is lost.
    private func syncWithFailedPush(_ sync: AccountLocalSync, _ failure: URLError.Code, landing: Bool) async {
        let service = self.service!
        let answering = AccountServiceStub.handler
        AccountServiceStub.handler = { request in
            guard request.method == "POST", request.path == "/v1/sync" else { return service.handle(request) }
            var reply = landing ? service.handle(request) : .noContent
            reply.failure = failure
            return reply
        }
        do {
            _ = try await sync.run()
            XCTFail("expected the push to fail")
        } catch {
            XCTAssertEqual(error as? AccountError, .unreachable)
        }
        AccountServiceStub.handler = answering
    }

    func testVoiceSettingSwitchedBackAfterAnUnansweredPushKeepsTheChoice() async throws {
        let key = SyncVoiceSettingKey.engine
        // What both sides agreed before the push: with this account, or with the one signed out of.
        for signedOut in [false, true] {
            useNewAccount()
            let store = FakeLocalStore(machines: [], settings: [key: .string("on_device")])
            var sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: [key])
            _ = try await sync.run()
            if signedOut {
                store.simulateSignOut()
                service.write("settings", key, body: nil)
                service.pruneTombstones()
                sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: [key])
            }

            store.setSetting(key, value: .string("openrouter"))
            await syncWithFailedPush(sync, .networkConnectionLost, landing: true)
            XCTAssertEqual(service.body("settings", key)?["value"] as? String, "openrouter", "the push landed")

            store.setSetting(key, value: .string("on_device"))
            _ = try await sync.run()
            XCTAssertEqual(store.settings[key], .string("on_device"), "signed out before: \(signedOut)")
            XCTAssertEqual(service.body("settings", key)?["value"] as? String, "on_device", "signed out before: \(signedOut)")
        }
    }

    func testVoiceSettingSwitchedBackAfterAPushThatWroteNothingTakesTheAccountsNewerValue() async throws {
        let key = SyncVoiceSettingKey.dictionary
        for refused in [false, true] {
            useNewAccount()
            let store = FakeLocalStore(machines: [], settings: [key: .string("agreed")])
            let sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: [key])
            _ = try await sync.run()

            store.setSetting(key, value: .string("edited"))
            if refused {
                service.pushRefusal = { _ in .error(409, "expired") }
                do {
                    _ = try await sync.run()
                    XCTFail("expected the push to be refused")
                } catch AccountError.refused(409, _, _, _, _) {}
                service.pushRefusal = nil
            } else {
                await syncWithFailedPush(sync, .notConnectedToInternet, landing: false)
            }
            XCTAssertEqual(store.syncedSettingsBaseline[key], .string("agreed"), "refused: \(refused)")
            store.setSetting(key, value: .string("agreed"))
            service.write("settings", key, body: ["value": "from-other-device"])
            _ = try await sync.run()
            assertBothHold("from-other-device", key, store, "refused: \(refused)")
        }
    }

    /// A state store whose saves can fail, as on a full disk.
    private final class FailingStateStore: SyncStateStore, @unchecked Sendable {
        private struct Full: Error {}
        private let kept = InMemorySyncStateStore()
        private var refusedSends: [UUID] = []
        var failing = false

        func loadSyncState() throws -> SyncState? { try kept.loadSyncState() }
        func saveSyncState(_ state: SyncState) throws {
            if failing { throw Full() }
            try kept.saveSyncState(state)
        }
        func deleteSyncState() throws { try kept.deleteSyncState() }
        func loadRefusedSends() -> [UUID] { refusedSends }
        func saveRefusedSends(_ ids: [UUID]) { refusedSends = ids }
    }

    func testARefusalThatCouldNotBeSavedStillRestoresTheAgreedValueAfterARestart() async throws {
        let key = SyncVoiceSettingKey.dictionary
        let states = FailingStateStore()
        let store = FakeLocalStore(machines: [], settings: [key: .string("agreed")])
        let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                        store: store, syncedSettingKeys: [key])
        _ = try await sync.run()

        store.setSetting(key, value: .string("edited"))
        service.pushRefusal = { _ in
            states.failing = true
            return .error(409, "expired")
        }
        do {
            _ = try await sync.run()
            XCTFail("expected the push to be refused")
        } catch AccountError.refused(409, _, _, _, _) {}
        service.pushRefusal = nil
        states.failing = false

        let relaunched = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                              store: store, syncedSettingKeys: [key])
        store.setSetting(key, value: .string("agreed"))
        service.write("settings", key, body: ["value": "from-other-device"])
        _ = try await relaunched.run()
        assertBothHold("from-other-device", key, store)
    }

    private func useNewAccount() {
        service = FakeSyncService()
        let service = self.service!
        AccountServiceStub.handler = { service.handle($0) }
    }

    /// The last push sent, for a test to deliver later: a request held up on the way.
    private func lastPush() throws -> AccountServiceStub.Request {
        try XCTUnwrap(AccountServiceStub.requests.last { $0.method == "POST" && $0.path == "/v1/sync" })
    }

    private func assertBothHold(_ value: String, _ key: String, _ store: FakeLocalStore, _ message: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(store.settings[key], .string(value), "here. \(message)", file: file, line: line)
        XCTAssertEqual(service.body("settings", key)?["value"] as? String, value, "on the account. \(message)",
                       file: file, line: line)
    }

    func testSecondPullMergesRemoteChangesBeforeRelaunch() async throws {
        let states = InMemorySyncStateStore()
        let store = FakeLocalStore(machines: [machine("local")], keys: [localID])
        let id = accountID.uuidString.lowercased()
        let key = SyncVoiceSettingKey.dictionary
        accountHost(accountID, nickname: "original", authKind: "key")
        let service = self.service!
        service.write("prompts", id, body: ["text": "original"])
        service.write("settings", key, body: ["value": "original"])
        func relaunched() throws -> AccountLocalSync {
            try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                 store: store, syncedSettingKeys: [key])
        }
        AccountServiceStub.handler = { request in
            let reply = service.handle(request)
            if request.method == "POST", request.path == "/v1/sync" {
                service.write("hosts", id, body: ["host": "fleet-hel1", "username": "jerry",
                                                   "nickname": "remote", "auth_kind": "key"])
                service.write("prompts", id, body: ["text": "remote"])
                service.write("settings", key, body: ["value": "remote"])
            }
            return reply
        }
        _ = try await relaunched().run()
        AccountServiceStub.handler = { service.handle($0) }
        XCTAssertEqual(store.machines.first { $0.id == accountID }?.nickname, "remote")
        XCTAssertEqual(store.prompts.first?.text, "remote")
        assertBothHold("remote", key, store)
        _ = try await relaunched().run()
        XCTAssertEqual(service.body("hosts", id)?["nickname"] as? String, "remote")
        XCTAssertEqual(service.body("prompts", id)?["text"] as? String, "remote")
        XCTAssertEqual(accountNickname, "local")
    }

    func testSecondPullKeepsLocalEditsFromBothWaitsAndAppliesRemoteRemoval() async throws {
        let store = FakeLocalStore(machines: [machine("local")], keys: [localID])
        let id = accountID.uuidString.lowercased()
        accountHost(accountID, authKind: "key")
        let service = self.service!
        service.write("prompts", id, body: ["text": "original"])
        let first = PullBarrier(), second = PullBarrier()
        first.arm()
        second.arm()
        AccountServiceStub.handler = { request in
            let reply = service.handle(request)
            if request.path == "/v1/sync" {
                if request.method == "GET" { first.waitIfArmed() }
                if request.method == "POST" { second.waitIfArmed() }
            }
            return reply
        }
        let sync = try AccountLocalSync(engine: engine(), store: store)
        let run = Task { try await sync.run() }
        let pulled = await first.waitUntilArrived()
        XCTAssertTrue(pulled)
        store.setPrompts([prompt("during first")])
        first.signalRelease()
        let pushed = await second.waitUntilArrived()
        XCTAssertTrue(pushed)
        store.putMachine(machine("during second"))
        service.write("hosts", id, body: nil)
        service.write("prompts", localID.uuidString.lowercased(), body: ["text": "competing"])
        second.signalRelease()
        _ = try await run.value
        XCTAssertFalse(first.didReleaseTimeOut || second.didReleaseTimeOut)
        XCTAssertEqual(store.machines, [machine("during second")])
        XCTAssertEqual(store.prompts.first { $0.id == localID }, prompt("during first"))
        _ = try await sync.run()
        XCTAssertEqual(accountNickname, "during second")
        XCTAssertEqual(accountPrompt?["text"] as? String, "during first")
    }

    func testEditDuringEitherWaitOutlivesRemoteDeletionAndRelaunch() async throws {
        let id = localID.uuidString.lowercased()
        for wait in ["GET", "POST"] {
            for action in ["keep", "remove here", "untouched", "recreated", "pruned", "delete again",
                           "failed conflict pull", "edit queued restore", "deleted before retry"] {
                useNewAccount()
                let service = self.service!
                let states = InMemorySyncStateStore()
                let store = FakeLocalStore(machines: [machine("original")], keys: [localID])
                store.setPrompts([prompt("original")])
                let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
                _ = try await sync.run()
                if wait == "POST" {
                    store.putMachine(LocalMachine(id: accountID, address: "new.local", username: "test",
                                                  nickname: "new", authKind: .key))
                }
                let barrier = PullBarrier()
                barrier.arm()
                AccountServiceStub.handler = { request in
                    if request.path == "/v1/sync", request.method == wait { barrier.waitIfArmed() }
                    return service.handle(request)
                }
                let run = Task { try await sync.run() }
                let arrived = await barrier.waitUntilArrived()
                XCTAssertTrue(arrived)
                if action != "untouched" {
                    store.putMachine(machine("edited"))
                    store.setPrompts([prompt("edited")])
                }
                service.write("hosts", id, body: nil)
                service.write("prompts", id, body: nil)
                let hostRev = try XCTUnwrap(service.rev("hosts", id))
                let promptRev = try XCTUnwrap(service.rev("prompts", id))
                barrier.signalRelease()
                _ = try await run.value
                XCTAssertFalse(barrier.didReleaseTimeOut)
                if action == "remove here" {
                    XCTAssertTrue(store.removeMachine(localID))
                    store.setPrompts([])
                }
                let saved = try JSONEncoder().encode(XCTUnwrap(states.loadSyncState()))
                let disk = InMemorySyncStateStore(state: try JSONDecoder().decode(SyncState.self, from: saved))
                func relaunched() throws -> AccountLocalSync {
                    try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: disk), store: store)
                }
                let retry = try relaunched()
                if action == "pruned" { service.pruneTombstones() }
                let loseRestore = ["failed conflict pull", "edit queued restore", "deleted before retry"].contains(action)
                if loseRestore {
                    AccountServiceStub.handler = { request in
                        if request.path == "/v1/sync", request.method == "POST" {
                            return .init(status: 204, body: "", failure: .networkConnectionLost)
                        }
                        return service.handle(request)
                    }
                    do {
                        _ = try await retry.run()
                        XCTFail("the restore should still be queued")
                    } catch AccountError.unreachable {}
                    let pending = try XCTUnwrap(disk.loadSyncState()).pending
                    XCTAssertEqual(pending.first { $0.key == SyncKey(.hosts, id) }?.baseRev, hostRev, action)
                    XCTAssertEqual(pending.first { $0.key == SyncKey(.prompts, id) }?.baseRev, promptRev, action)
                    if action == "edit queued restore" { store.putMachine(machine("newer")) }
                }
                if action == "recreated" || loseRestore {
                    accountHost(localID, host: "pi.local", nickname: "web", authKind: "key")
                    service.write("prompts", id, body: ["text": "web"])
                    let deleted = action == "deleted before retry"
                    if deleted {
                        service.write("hosts", id, body: nil)
                        service.write("prompts", id, body: nil)
                    }
                    if action == "failed conflict pull" {
                        AccountServiceStub.handler = { request in
                            if request.method == "GET" { return .init(status: 204, body: "", failure: .networkConnectionLost) }
                            return service.handle(request)
                        }
                        do {
                            _ = try await retry.run()
                            XCTFail("the pull after the conflict should fail")
                        } catch AccountError.unreachable {}
                    }
                    AccountServiceStub.handler = { service.handle($0) }
                    let recovered = try await relaunched().run()
                    XCTAssertEqual(recovered.conflicts, 2, action)
                    XCTAssertNotNil(recovered.problems, action)
                    XCTAssertEqual(store.machines.first { $0.id == localID }, deleted ? nil : machine("web"), action)
                    XCTAssertEqual(store.prompts, deleted ? [] : [prompt("web")], action)
                    let settled = try await relaunched().run()
                    XCTAssertNil(settled.problems, action)
                    XCTAssertEqual(accountNickname, deleted ? nil : "web", action)
                    XCTAssertEqual(accountPrompt?["text"] as? String, deleted ? nil : "web", action)
                    continue
                }
                let restored = try await retry.run()
                XCTAssertEqual(restored.conflicts, 0, action)
                if action == "delete again" {
                    service.write("hosts", id, body: nil)
                    store.refuseRemoval = true
                    _ = try await retry.run()
                    store.refuseRemoval = false
                    _ = try await relaunched().run()
                    XCTAssertNil(accountNickname)
                    XCTAssertFalse(store.machines.contains { $0.id == localID })
                    continue
                }
                let keep = action == "keep" || action == "pruned"
                XCTAssertEqual(store.hasSecret(localID, kind: .key), keep, wait)
                XCTAssertEqual(store.machines.first { $0.id == localID }, keep ? machine("edited") : nil, wait)
                XCTAssertEqual(store.prompts, keep ? [prompt("edited")] : [], wait)
                XCTAssertEqual(accountNickname, keep ? "edited" : nil, wait)
                XCTAssertEqual(accountPrompt?["text"] as? String, keep ? "edited" : nil, wait)
                if keep {
                    let changes = try XCTUnwrap(lastPush().json["changes"] as? [[String: Any]])
                    let byKind = Dictionary(uniqueKeysWithValues: changes.map { ($0["collection"] as? String, $0["base_rev"] as? Int) })
                    XCTAssertEqual(byKind["hosts"] ?? nil, action == "pruned" ? 0 : hostRev)
                    XCTAssertEqual(byKind["prompts"] ?? nil, action == "pruned" ? 0 : promptRev)
                }
            }
        }
    }

    func testMachineEditedAfterRefusedRestoreUsesLatestDeletionOnRelaunch() async throws {
        let id = localID.uuidString.lowercased()
        let key = SyncKey(.hosts, id)
        enum Pruning { case never, beforeRetry, afterLostPush }
        for pruning in [Pruning.never, .beforeRetry, .afterLostPush] {
            for recreated in [false, true] {
                useNewAccount()
                let service = self.service!
                let states = InMemorySyncStateStore()
                let engine = try SyncEngine(session: makeStubSession(), store: states)
                let store = FakeLocalStore(machines: [machine("sent")], keys: [localID])
                accountHost(localID, authKind: "key")
                service.write("hosts", id, body: nil)
                _ = try await engine.sync()
                let sent = try XCTUnwrap(AccountLocalSync.syncBody(machine("sent"), label: nil))
                try await engine.stage(.upsert(key, .host(sent), baseRev: await engine.serverRev(key)))

                // Another device restores and deletes it again before this queued restore arrives.
                accountHost(localID, authKind: "key")
                service.write("hosts", id, body: nil)
                let deletion = try XCTUnwrap(service.rev("hosts", id))
                AccountServiceStub.handler = { request in
                    if request.method == "GET", request.path == "/v1/sync" { return .error(503, "unavailable") }
                    return service.handle(request)
                }
                do {
                    _ = try await AccountLocalSync(engine: engine, store: store).run()
                    XCTFail("expected the pull after the conflict to fail")
                } catch AccountError.refused(503, _, _, _, _) {}
                let refused = try XCTUnwrap(states.loadSyncState())
                XCTAssertEqual(refused.refusedMachines?[id], sent)
                store.putMachine(machine("later"))
                if pruning == .beforeRetry { service.pruneTombstones() }
                func relaunched(_ state: SyncState) throws -> (AccountLocalSync, InMemorySyncStateStore) {
                    let saved = try JSONEncoder().encode(state)
                    let disk = InMemorySyncStateStore(state: try JSONDecoder().decode(SyncState.self, from: saved))
                    return try (AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: disk), store: store), disk)
                }
                let (initial, disk) = try relaunched(refused)
                let retry: AccountLocalSync
                if pruning == .afterLostPush {
                    await syncWithFailedPush(initial, .networkConnectionLost, landing: false)
                    let queued = try XCTUnwrap(disk.loadSyncState())
                    XCTAssertEqual(queued.pending.first { $0.key == key }?.baseRev, deletion)
                    service.pruneTombstones()
                    retry = try relaunched(queued).0
                } else {
                    retry = initial
                }
                let expectedBase = pruning == .never ? deletion : 0
                AccountServiceStub.handler = { request in
                    if recreated, request.path == "/v1/sync", request.method == "POST",
                       let changes = request.json["changes"] as? [[String: Any]],
                       changes.contains(where: { $0["id"] as? String == id && $0["base_rev"] as? Int == expectedBase }) {
                        service.write("hosts", id, body: ["host": "pi.local", "username": "jerry",
                                                          "nickname": "web", "auth_kind": "key"])
                    }
                    return service.handle(request)
                }
                let summary = try await retry.run()
                let changes = try XCTUnwrap(lastPush().json["changes"] as? [[String: Any]])
                XCTAssertEqual(changes.first { $0["id"] as? String == id }?["base_rev"] as? Int, expectedBase)
                let expected = recreated ? "web" : "later"
                XCTAssertEqual(accountNickname, expected)
                XCTAssertEqual(store.machines, [machine(expected)])
                XCTAssertTrue(store.hasSecret(localID, kind: .key))
                XCTAssertEqual(summary.conflicts, recreated ? 1 : 0)
                AccountServiceStub.handler = { service.handle($0) }
                let settled = try await retry.run()
                XCTAssertNil(settled.problems)
                XCTAssertEqual(accountNickname, expected)
            }
        }
    }

    func testAuthKindCorrectionKeepsANewerAccountRenameAfterRefusedRestore() async throws {
        let id = localID.uuidString.lowercased()
        let key = SyncKey(.hosts, id)
        for loseCorrection in [false, true] {
            useNewAccount()
            let service = self.service!
            let states = InMemorySyncStateStore()
            let engine = try SyncEngine(session: makeStubSession(), store: states)
            let store = FakeLocalStore(machines: [machine("sent")], keys: [localID])
            accountHost(localID, authKind: "key")
            service.write("hosts", id, body: nil)
            _ = try await engine.sync()
            let sent = try XCTUnwrap(AccountLocalSync.syncBody(machine("sent"), label: nil))
            try await engine.stage(.upsert(key, .host(sent), baseRev: await engine.serverRev(key)))
            accountHost(localID, host: "pi.local", nickname: "web", authKind: "password")
            let sync = AccountLocalSync(engine: engine, store: store)
            if loseCorrection {
                AccountServiceStub.handler = { request in
                    if request.method == "GET", request.path == "/v1/sync" { return .error(503, "unavailable") }
                    return service.handle(request)
                }
                do {
                    _ = try await sync.run()
                    XCTFail("expected the pull after the conflict to fail")
                } catch AccountError.refused(503, _, _, _, _) {}
                await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
                accountHost(localID, host: "pi.local", nickname: "newer", authKind: "password")
                AccountServiceStub.handler = { service.handle($0) }
            } else {
                // Rename just before the correction, not before the original restore.
                AccountServiceStub.handler = { request in
                    if request.method == "POST", request.path == "/v1/sync",
                       let changes = request.json["changes"] as? [[String: Any]],
                       let host = changes.first?["body"] as? [String: Any], host["nickname"] as? String == "web" {
                        service.write("hosts", id, body: ["host": "pi.local", "username": "jerry",
                                                          "nickname": "newer", "auth_kind": "password"])
                    }
                    return service.handle(request)
                }
            }
            let retry = try SyncEngine(session: makeStubSession(), store: states)
            let resumed = AccountLocalSync(engine: retry, store: store)
            let result = try await resumed.run()
            XCTAssertGreaterThan(result.conflicts, 0)
            XCTAssertEqual(accountNickname, "newer")
            XCTAssertEqual(store.machines, [machine("newer")])
            _ = try await resumed.run()
            XCTAssertEqual(accountNickname, "newer")
            XCTAssertEqual(serverAuthKind(localID), "key")
            XCTAssertTrue(store.hasSecret(localID, kind: .key))
        }
    }

    func testMachineEditReplacesAnUnansweredAuthCorrectionWithoutLosingItsKey() async throws {
        for landed in [false, true] {
            for deleted in [false, true] {
                useNewAccount()
                let states = InMemorySyncStateStore()
                let store = FakeLocalStore(machines: [machine("original")], keys: [localID])
                func relaunched() throws -> AccountLocalSync {
                    try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
                }
                let sync = try relaunched()
                _ = try await sync.run()
                accountHost(localID, host: "pi.local", nickname: "original", authKind: "password")
                await syncWithFailedPush(sync, .networkConnectionLost, landing: landed)
                XCTAssertEqual(serverAuthKind(localID), landed ? "key" : "password")
                store.putMachine(machine("mine"))
                if deleted {
                    service.write("hosts", localID.uuidString.lowercased(), body: nil)
                } else {
                    accountHost(localID, host: "pi.local", nickname: "web", authKind: "key")
                }
                let result = try await relaunched().run()
                XCTAssertNil(result.problems)
                XCTAssertEqual(accountNickname, "mine")
                XCTAssertEqual(store.machines, [machine("mine")])
                XCTAssertTrue(store.hasSecret(localID, kind: .key))
            }
        }
    }

    func testRefusedAutomaticCorrectionDoesNotReportAUserConflict() async throws {
        for failPull in [false, true] {
            useNewAccount()
            let service = self.service!
            let states = InMemorySyncStateStore()
            let store = FakeLocalStore(machines: [machine("original")], keys: [localID])
            let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
            _ = try await sync.run()
            accountHost(localID, host: "pi.local", nickname: "original", authKind: "password")
            await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
            accountHost(localID, host: "pi.local", nickname: "web", authKind: "password")
            if failPull {
                AccountServiceStub.handler = { request in
                    if request.method == "GET", request.path == "/v1/sync" { return .error(503, "unavailable") }
                    return service.handle(request)
                }
                do {
                    _ = try await sync.run()
                    XCTFail("expected the pull after the refused correction to fail")
                } catch AccountError.refused(503, _, _, _, _) {}
                AccountServiceStub.handler = { service.handle($0) }
            }
            let resumed = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
            let result = try await resumed.run()
            XCTAssertNil(result.problems)
            XCTAssertEqual(store.machines, [machine("web")])
            XCTAssertEqual(accountNickname, "web")
            XCTAssertEqual(serverAuthKind(localID), "key")
        }
    }

    func testQuotaPullConfirmsOurOwnUploadWithoutRefusingTheNextEdit() async throws {
        let id = localID.uuidString.lowercased()
        enum Action: CaseIterable { case noEdit, editBeforePull, editAfterPull, deleteBeforeEdit, deleteAfterEdit, failedPull, recreate }
        for restoring in [false, true] {
            for action in Action.allCases {
                useNewAccount()
                let service = self.service!
                if restoring {
                    accountHost(localID, authKind: "key")
                    service.write("prompts", id, body: ["text": "old"])
                    service.write("hosts", id, body: nil)
                    service.write("prompts", id, body: nil)
                }
                let states = InMemorySyncStateStore()
                let store = FakeLocalStore(machines: [machine("sent")], keys: [localID])
                store.setPrompts([prompt("sent")])
                func relaunched() throws -> AccountLocalSync {
                    try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
                }
                func edit() {
                    store.putMachine(machine("later"))
                    store.setPrompts([prompt("later")])
                }

                await syncWithFailedPush(try relaunched(), .networkConnectionLost, landing: true)
                if [Action.editBeforePull, .deleteAfterEdit, .failedPull, .recreate].contains(action) { edit() }
                service.pushRefusal = { _ in .error(403, "quota") }
                let sync = try relaunched()
                let blocked = try await sync.run()
                XCTAssertTrue(blocked.overQuota)
                XCTAssertEqual(accountNickname, "sent")
                XCTAssertEqual(accountPrompt?["text"] as? String, "sent")

                if [Action.deleteBeforeEdit, .deleteAfterEdit, .failedPull, .recreate].contains(action) {
                    service.write("hosts", id, body: nil)
                    service.write("prompts", id, body: nil)
                }
                if action == .recreate {
                    accountHost(localID, host: "pi.local", nickname: "web", authKind: "key")
                    service.write("prompts", id, body: ["text": "web"])
                }
                if action == .editAfterPull || action == .deleteBeforeEdit { edit() }
                service.pushRefusal = nil
                if action == .failedPull {
                    // This engine already has the service clock, so its GET follows the push.
                    AccountServiceStub.handler = { request in
                        if request.method == "GET", request.path == "/v1/sync" { return .error(503, "unavailable") }
                        return service.handle(request)
                    }
                    do {
                        _ = try await sync.run()
                        XCTFail("expected the pull after the deletion to fail")
                    } catch AccountError.refused(503, _, _, _, _) {}
                    AccountServiceStub.handler = { service.handle($0) }
                }
                let result = try await relaunched().run()
                let expected = action == .recreate ? "web" : (action == .noEdit ? "sent" : "later")
                XCTAssertEqual(result.conflicts, action == .recreate ? 2 : 0, "\(action)")
                XCTAssertEqual(accountNickname, expected, "\(action)")
                XCTAssertEqual(accountPrompt?["text"] as? String, expected, "\(action)")
                XCTAssertEqual(store.machines, [machine(expected)], "\(action)")
                XCTAssertEqual(store.prompts, [prompt(expected)], "\(action)")
                XCTAssertTrue(store.hasSecret(localID, kind: .key), "\(action)")
            }
        }
    }

    func testQuotaPullConfirmsAnExistingPromptEditBeforeAnotherEdit() async throws {
        let states = InMemorySyncStateStore()
        let store = FakeLocalStore(machines: [])
        store.setPrompts([prompt("original")])
        func relaunched() throws -> AccountLocalSync {
            try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
        }
        _ = try await relaunched().run()
        store.setPrompts([prompt("sent")])
        await syncWithFailedPush(try relaunched(), .networkConnectionLost, landing: true)
        service.pushRefusal = { _ in .error(403, "quota") }
        let blocked = try await relaunched().run()
        XCTAssertTrue(blocked.overQuota)
        XCTAssertEqual(accountPrompt?["text"] as? String, "sent")
        store.setPrompts([prompt("later")])
        service.pushRefusal = nil
        let result = try await relaunched().run()
        XCTAssertNil(result.problems)
        XCTAssertEqual(accountPrompt?["text"] as? String, "later")
        XCTAssertEqual(store.prompts, [prompt("later")])
    }

    func testQuotaPullSeesDeletionOfUnansweredUploadAndKeepsOnlyLaterEdits() async throws {
        enum Action: CaseIterable { case unchanged, editBeforePull, editAfterPull, loseRetryThenEdit, recreate, recreateAfterLoss }
        let id = localID.uuidString.lowercased()
        for restoring in [false, true] {
            for action in Action.allCases {
                useNewAccount()
                if restoring {
                    accountHost(localID, authKind: "key")
                    service.write("prompts", id, body: ["text": "old"])
                    service.write("hosts", id, body: nil)
                    service.write("prompts", id, body: nil)
                }
                let states = InMemorySyncStateStore()
                let store = FakeLocalStore(machines: [machine("sent")], keys: [localID])
                store.setPrompts([prompt("sent")])
                func relaunched() throws -> AccountLocalSync {
                    try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
                }
                func edit() {
                    store.putMachine(machine("later"))
                    store.setPrompts([prompt("later")])
                }

                await syncWithFailedPush(try relaunched(), .networkConnectionLost, landing: true)
                XCTAssertEqual(accountNickname, "sent")
                XCTAssertEqual(accountPrompt?["text"] as? String, "sent")
                service.write("hosts", id, body: nil)
                service.write("prompts", id, body: nil)
                if action == .editBeforePull { edit() }
                service.pushRefusal = { _ in .error(403, "quota") }
                let blocked = try await relaunched().run()
                XCTAssertTrue(blocked.overQuota)
                service.pushRefusal = nil
                if action == .loseRetryThenEdit || action == .recreateAfterLoss {
                    await syncWithFailedPush(try relaunched(), .networkConnectionLost, landing: false)
                }
                if action != .unchanged && action != .editBeforePull { edit() }
                let recreated = action == .recreate || action == .recreateAfterLoss
                if recreated {
                    accountHost(localID, host: "pi.local", nickname: "web", authKind: "key")
                    service.write("prompts", id, body: ["text": "web"])
                }

                let result = try await relaunched().run()
                let expected: String? = action == .unchanged ? nil : (recreated ? "web" : "later")
                let context = "\(action), restoring: \(restoring)"
                XCTAssertEqual(result.conflicts, action == .unchanged || recreated ? 2 : 0, context)
                XCTAssertEqual(accountNickname, expected, context)
                XCTAssertEqual(accountPrompt?["text"] as? String, expected, context)
                XCTAssertEqual(store.machines, expected.map { [machine($0)] } ?? [], context)
                XCTAssertEqual(store.prompts, expected.map { [prompt($0)] } ?? [], context)
                XCTAssertEqual(store.hasSecret(localID, kind: .key), expected != nil, context)
            }
        }
    }

    func testQuotaPullDoesNotLetQueuedRestoresOverwriteRecreatedItems() async throws {
        let id = localID.uuidString.lowercased()
        for edited in [false, true] {
            useNewAccount()
            accountHost(localID, authKind: "key")
            service.write("prompts", id, body: ["text": "old"])
            service.write("hosts", id, body: nil)
            service.write("prompts", id, body: nil)
            let states = InMemorySyncStateStore()
            let store = FakeLocalStore(machines: [machine("restore")], keys: [localID])
            store.setPrompts([prompt("restore")])
            func relaunched() throws -> AccountLocalSync {
                try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
            }

            service.pushRefusal = { _ in .error(403, "quota") }
            let first = try await relaunched().run()
            XCTAssertTrue(first.overQuota)
            accountHost(localID, host: "pi.local", nickname: "web", authKind: "key")
            service.write("prompts", id, body: ["text": "web"])
            let second = try await relaunched().run()
            XCTAssertTrue(second.overQuota)
            XCTAssertEqual(store.machines, [machine("restore")])
            XCTAssertEqual(store.prompts, [prompt("restore")])

            if edited {
                store.putMachine(machine("mine"))
                store.setPrompts([prompt("mine")])
            }
            service.pushRefusal = nil
            let result = try await relaunched().run()
            XCTAssertEqual(result.conflicts, 2)
            XCTAssertEqual(accountNickname, "web")
            XCTAssertEqual(accountPrompt?["text"] as? String, "web")
            XCTAssertEqual(store.machines, [machine("web")])
            XCTAssertEqual(store.prompts, [prompt("web")])
            XCTAssertTrue(store.hasSecret(localID, kind: .key))
        }
    }

    func testLaterMachineAndPromptEditsSurviveDeletionOfAnUnansweredRestore() async throws {
        let id = localID.uuidString.lowercased()
        for restoring in [false, true] {
            for edited in [false, true] {
                useNewAccount()
                if restoring {
                    accountHost(localID, authKind: "key")
                    service.write("prompts", id, body: ["text": "old"])
                    service.write("hosts", id, body: nil)
                    service.write("prompts", id, body: nil)
                }
                let states = InMemorySyncStateStore()
                let store = FakeLocalStore(machines: [machine("sent")], keys: [localID])
                store.setPrompts([prompt("sent")])
                func relaunched() throws -> AccountLocalSync {
                    try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
                }
                await syncWithFailedPush(try relaunched(), .networkConnectionLost, landing: true)
                XCTAssertEqual(accountNickname, "sent")
                XCTAssertEqual(accountPrompt?["text"] as? String, "sent")
                service.write("hosts", id, body: nil)
                service.write("prompts", id, body: nil)
                if edited {
                    store.putMachine(machine("later"))
                    store.setPrompts([prompt("later")])
                }
                let result = try await relaunched().run()
                XCTAssertEqual(result.conflicts, edited ? 0 : 2)
                XCTAssertEqual(store.machines, edited ? [machine("later")] : [])
                XCTAssertEqual(store.hasSecret(localID, kind: .key), edited)
                XCTAssertEqual(store.prompts, edited ? [prompt("later")] : [])
                XCTAssertEqual(accountNickname, edited ? "later" : nil)
                XCTAssertEqual(accountPrompt?["text"] as? String, edited ? "later" : nil)
            }
        }
    }

    func testEditAfterUnansweredMachineCreateSurvivesDeletionButNotRecreation() async throws {
        let id = localID.uuidString.lowercased()
        enum Action { case unchanged, edit, failedPull, recreate }
        let cases: [(Action, String?, Int)] = [
            (.unchanged, nil, 1), (.edit, "later", 0), (.failedPull, "later", 0), (.recreate, "web", 1),
        ]
        for (action, expected, conflicts) in cases {
            useNewAccount()
            let service = self.service!
            let states = InMemorySyncStateStore()
            let store = FakeLocalStore(machines: [machine("first")], keys: [localID])
            func relaunched() throws -> AccountLocalSync {
                try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
            }
            let initial = try relaunched()
            await syncWithFailedPush(initial, .networkConnectionLost, landing: true)
            XCTAssertEqual(accountNickname, "first")
            service.write("hosts", id, body: nil)
            let deleted = try XCTUnwrap(service.rev("hosts", id))
            if action != .unchanged { store.putMachine(machine("later")) }
            if action == .failedPull {
                AccountServiceStub.handler = { request in
                    if request.method == "GET", request.path == "/v1/sync" { return .error(503, "unavailable") }
                    return service.handle(request)
                }
                do {
                    _ = try await initial.run()
                    XCTFail("expected the pull after the deletion to fail")
                } catch AccountError.refused(503, _, _, _, _) {}
                AccountServiceStub.handler = { service.handle($0) }
            }
            if action == .recreate {
                AccountServiceStub.handler = { request in
                    if request.method == "POST", request.path == "/v1/sync",
                       let changes = request.json["changes"] as? [[String: Any]],
                       changes.first?["base_rev"] as? Int == deleted {
                        service.write("hosts", id, body: ["host": "pi.local", "username": "jerry",
                                                          "nickname": "web", "auth_kind": "key"])
                    }
                    return service.handle(request)
                }
            }
            let summary = try await relaunched().run()
            XCTAssertEqual(accountNickname, expected, "\(action)")
            XCTAssertEqual(store.machines, expected.map { [machine($0)] } ?? [], "\(action)")
            XCTAssertEqual(store.hasSecret(localID, kind: .key), action != .unchanged, "\(action)")
            XCTAssertEqual(summary.conflicts, conflicts, "\(action)")
            let settled = try await relaunched().run()
            XCTAssertNil(settled.problems)
            XCTAssertEqual(accountNickname, expected)
        }
    }

    func testConflictNoticeSurvivesFailedSecondPush() async throws {
        let service = self.service!
        let states = InMemorySyncStateStore()
        let store = FakeLocalStore(machines: [])
        store.setPrompts([prompt("original")])
        let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
        _ = try await sync.run()
        store.setPrompts([prompt("phone")])
        service.write("prompts", localID.uuidString.lowercased(), body: ["text": "web"])
        store.putMachine(machine("new"))
        AccountServiceStub.handler = { request in
            if let changes = request.json["changes"] as? [[String: Any]],
               changes.contains(where: { $0["collection"] as? String == "hosts" }) {
                return .init(status: 204, body: "", failure: .networkConnectionLost)
            }
            return service.handle(request)
        }
        do {
            _ = try await sync.run()
            XCTFail("expected the machine upload to fail")
        } catch AccountError.unreachable {}
        XCTAssertEqual(store.prompts, [prompt("web")])
        AccountServiceStub.handler = { service.handle($0) }
        let retry = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
        let recovery = try await retry.run()
        XCTAssertEqual(recovery.conflicts, 1)
        XCTAssertNotNil(recovery.problems)
        XCTAssertEqual(accountNickname, "new")
        XCTAssertEqual(accountPrompt?["text"] as? String, "web")
        let settled = try await retry.run()
        XCTAssertNil(settled.problems)
    }

    func testLocalRefusalReportedOnceAcrossTwoMerges() async throws {
        let service = self.service!
        let bad = machine(String(repeating: "N", count: 43))
        let good = LocalMachine(id: accountID, address: "new.local", username: "test", nickname: "new", authKind: .key)
        let store = FakeLocalStore(machines: [bad, good], keys: [localID])
        let id = localID.uuidString.lowercased()
        AccountServiceStub.handler = { request in
            let reply = service.handle(request)
            if request.path == "/v1/sync", request.method == "POST" {
                service.write("prompts", id, body: ["text": "remote"])
            }
            return reply
        }
        let sync = try AccountLocalSync(engine: engine(), store: store)
        let summary = try await sync.run()
        XCTAssertEqual(summary.rejected.count, 1)
        XCTAssertEqual(store.prompts, [prompt("remote")])
        XCTAssertTrue(store.machines.contains(bad))
        XCTAssertNil(accountNickname)
        XCTAssertEqual(service.body("hosts", accountID.uuidString.lowercased())?["nickname"] as? String, "new")
    }

    func testSecondPullDoesNotDeleteARefusedLocalCreate() async throws {
        let store = FakeLocalStore(machines: [machine("local")], keys: [localID])
        let sync = try AccountLocalSync(engine: engine(), store: store)
        service.pushRefusal = { _ in .json(400, ["error": "invalid_item", "field": "host", "index": 0]) }
        let summary = try await sync.run()
        XCTAssertEqual(summary.rejected.count, 1)
        XCTAssertEqual(store.machines, [machine("local")])
        XCTAssertNil(accountNickname)
        service.pushRefusal = nil
        _ = try await sync.run()
        XCTAssertEqual(accountNickname, "local")
    }

    func testFailedFirstPushDoesNotTurnUnmergedAccountEditsIntoLocalChanges() async throws {
        let key = SyncVoiceSettingKey.engine
        let states = InMemorySyncStateStore()
        let store = FakeLocalStore(machines: [machine("pi")], keys: [localID])
        let promptID = UUID()
        let id = promptID.uuidString.lowercased()
        store.setPrompts([LocalPrompt(id: promptID, title: "", text: "old")])
        func relaunched() throws -> AccountLocalSync {
            try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                 store: store, syncedSettingKeys: [key])
        }
        _ = try await relaunched().run()
        store.setSetting(key, value: .string("openrouter"))
        accountHost(localID, host: "pi.local", nickname: "remote", authKind: "key")
        service.write("prompts", id, body: ["text": "remote", "order": 0])

        service.pushRefusal = { _ in .error(503, "unavailable") }
        do {
            _ = try await relaunched().run()
            XCTFail("expected the push to fail")
        } catch AccountError.refused(503, _, _, _, _) {}
        service.pushRefusal = nil
        _ = try await relaunched().run()

        XCTAssertEqual(store.machines, [machine("remote")])
        XCTAssertEqual(accountNickname, "remote")
        XCTAssertEqual(store.prompts, [LocalPrompt(id: promptID, title: "", text: "remote")])
        XCTAssertEqual(service.body("prompts", id)?["text"] as? String, "remote")
        assertBothHold("openrouter", key, store)
    }

    func testOtherDeviceCanReturnToAConfirmedResendAfterAnInterveningChange() async throws {
        let key = SyncVoiceSettingKey.engine
        let states = InMemorySyncStateStore()
        let store = FakeLocalStore(machines: [machine("pi")], keys: [localID], settings: [key: .string("on_device")])
        let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                        store: store, syncedSettingKeys: [key])
        _ = try await sync.run()
        store.setSetting(key, value: .string("openrouter"))
        store.putMachine(machine("renamed"))
        await syncWithFailedPush(sync, .networkConnectionLost, landing: true)
        _ = try await sync.run()
        assertBothHold("openrouter", key, store)
        XCTAssertEqual(accountNickname, "renamed")

        service.write("settings", key, body: ["value": "on_device"])
        accountHost(localID, host: "pi.local", nickname: "pi", authKind: "key")
        _ = try await sync.run()
        assertBothHold("on_device", key, store)
        XCTAssertEqual(store.machines, [machine("pi")])

        service.write("settings", key, body: ["value": "openrouter"])
        accountHost(localID, host: "pi.local", nickname: "renamed", authKind: "key")
        let relaunched = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                              store: store, syncedSettingKeys: [key])
        _ = try await relaunched.run()
        assertBothHold("openrouter", key, store)
        XCTAssertEqual(store.machines, [machine("renamed")])
        XCTAssertEqual(accountNickname, "renamed")
    }

    func testVoiceSettingSwitchedBackSurvivesAPushThatLandsAfterALaterSync() async throws {
        let key = SyncVoiceSettingKey.engine
        // Switched back at once, or after the same value was sent again and answered.
        for resent in [false, true] {
            useNewAccount()
            let store = FakeLocalStore(machines: [], settings: [key: .string("on_device")])
            let sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: [key])
            _ = try await sync.run()

            store.setSetting(key, value: .string("openrouter"))
            await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
            let held = try lastPush()
            if resent {
                _ = try await sync.run()
                assertBothHold("openrouter", key, store)
            }
            store.setSetting(key, value: .string("on_device"))
            _ = try await sync.run()
            assertBothHold("on_device", key, store, "before the landing, resent: \(resent)")

            XCTAssertEqual(service.handle(held).status, 200)
            XCTAssertEqual(service.body("settings", key)?["value"] as? String, "openrouter", "the held push landed")
            _ = try await sync.run()
            assertBothHold("on_device", key, store, "after the landing, resent: \(resent)")
        }
    }

    func testVoiceSettingSwitchedBackSurvivesTheAppEndingMidPush() async throws {
        final class Copy: @unchecked Sendable { var state: SyncState? }
        let key = SyncVoiceSettingKey.engine
        // The push lands before the next launch, or only after that launch has synced.
        for late in [false, true] {
            useNewAccount()
            let service = self.service!
            let states = InMemorySyncStateStore()
            let store = FakeLocalStore(machines: [], settings: [key: .string("on_device")])
            let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                            store: store, syncedSettingKeys: [key])
            _ = try await sync.run()
            let baseline = store.syncedSettingsBaseline

            store.setSetting(key, value: .string("openrouter"))
            // What is saved while the push is out is all the next launch has.
            let copy = Copy()
            AccountServiceStub.handler = { request in
                if request.method == "POST", request.path == "/v1/sync" {
                    copy.state = try? JSONDecoder().decode(
                        SyncState.self, from: JSONEncoder().encode(states.loadSyncState()))
                    if late { return AccountServiceStub.Reply(status: 204, body: "", failure: .networkConnectionLost) }
                }
                return service.handle(request)
            }
            _ = try? await sync.run()
            let held = try lastPush()
            AccountServiceStub.handler = { service.handle($0) }

            let relaunched = FakeLocalStore(machines: [], settings: [key: .string("openrouter")])
            relaunched.syncedSettingsBaseline = baseline
            let saved = InMemorySyncStateStore(state: try XCTUnwrap(copy.state))
            let next = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: saved),
                                            store: relaunched, syncedSettingKeys: [key])
            relaunched.setSetting(key, value: .string("on_device"))
            _ = try await next.run()
            assertBothHold("on_device", key, relaunched, "first sync, late: \(late)")
            if late {
                XCTAssertEqual(service.handle(held).status, 200)
                XCTAssertEqual(service.body("settings", key)?["value"] as? String, "openrouter", "the push landed")
                _ = try await next.run()
                assertBothHold("on_device", key, relaunched, "after the landing")
            }
        }
    }

    func testAnotherDevicesNewerValueWinsWhileAPushMayStillLand() async throws {
        let key = SyncVoiceSettingKey.dictionary
        let store = FakeLocalStore(machines: [], settings: [key: .string("agreed")])
        let sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: [key])
        _ = try await sync.run()
        store.setSetting(key, value: .string("edited"))
        await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
        store.setSetting(key, value: .string("agreed"))
        _ = try await sync.run()

        service.write("settings", key, body: ["value": "from-other-device"])
        _ = try await sync.run()
        assertBothHold("from-other-device", key, store)
    }

    func testAPushPastItsDeadlineIsRefusedAndTheSameValueFromAnotherDeviceIsTaken() async throws {
        let key = SyncVoiceSettingKey.engine
        let store = FakeLocalStore(machines: [], settings: [key: .string("on_device")])
        let sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: [key])
        _ = try await sync.run()
        store.setSetting(key, value: .string("openrouter"))
        await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
        let held = try lastPush()
        store.setSetting(key, value: .string("on_device"))
        _ = try await sync.run()

        service.advanceClock(byMs: 10 * 60_000)
        XCTAssertEqual(service.handle(held).status, 409)
        service.write("settings", key, body: ["value": "openrouter"])
        _ = try await sync.run()
        assertBothHold("openrouter", key, store)
    }

    func testAPushLostOnOneAccountDoesNotCountOnTheNext() async throws {
        let key = SyncVoiceSettingKey.engine
        let store = FakeLocalStore(machines: [], settings: [key: .string("on_device")])
        let eng = try engine()
        let sync = AccountLocalSync(engine: eng, store: store, syncedSettingKeys: [key])
        _ = try await sync.run()
        store.setSetting(key, value: .string("openrouter"))
        await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
        store.setSetting(key, value: .string("on_device"))
        _ = try await sync.run()

        try await eng.clear()
        store.simulateSignOut()
        useNewAccount()
        for value in ["a", "b", "c", "openrouter"] { service.write("settings", key, body: ["value": value]) }
        _ = try await sync.run()
        assertBothHold("openrouter", key, store)
    }

    private func machine(_ nickname: String) -> LocalMachine {
        LocalMachine(id: localID, address: "pi.local", username: "jerry", nickname: nickname, authKind: .key)
    }

    private var accountNickname: String? {
        service.body("hosts", localID.uuidString.lowercased())?["nickname"] as? String
    }

    func testMachineRenamedBackSurvivesAPushThatLandsAfterALaterSync() async throws {
        let store = FakeLocalStore(machines: [machine("pi")], keys: [localID])
        let sync = try AccountLocalSync(engine: engine(), store: store)
        _ = try await sync.run()

        store.putMachine(machine("renamed"))
        await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
        let held = try lastPush()
        store.putMachine(machine("pi"))
        _ = try await sync.run()
        XCTAssertEqual(accountNickname, "pi")

        XCTAssertEqual(service.handle(held).status, 200)
        XCTAssertEqual(accountNickname, "renamed", "the held push landed")
        _ = try await sync.run()
        XCTAssertEqual(store.machines, [machine("pi")])
        XCTAssertEqual(accountNickname, "pi")

        // The landing is dealt with: another device's rename is taken as before.
        accountHost(localID, host: "pi.local", nickname: "from the other phone", authKind: "key")
        _ = try await sync.run()
        XCTAssertEqual(store.machines, [machine("from the other phone")])
    }

    func testNewMachineAndPromptRemovedAfterAnUnansweredPushStayRemoved() async throws {
        for landing in [false, true] {
            useNewAccount()
            let promptID = UUID()
            let store = FakeLocalStore(machines: [machine("pi")], keys: [localID])
            store.setPrompts([LocalPrompt(id: promptID, title: "", text: "status?")])
            let states = InMemorySyncStateStore()
            let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                            store: store)
            await syncWithFailedPush(sync, .networkConnectionLost, landing: landing)
            let held = try lastPush()

            XCTAssertTrue(store.removeMachine(localID))
            store.setPrompts([])
            _ = try await sync.run()
            XCTAssertEqual(store.machines, [], "landed: \(landing)")
            XCTAssertEqual(store.prompts, [], "landed: \(landing)")
            XCTAssertNil(accountNickname, "landed: \(landing)")
            XCTAssertNil(service.body("prompts", promptID.uuidString.lowercased()), "landed: \(landing)")

            if !landing {
                // Both creates reach the account after the first removal. Reconcile them
                // and discard the obsolete landing records once the deletions succeed.
                XCTAssertEqual(service.handle(held).status, 200)
                XCTAssertNotNil(accountNickname)
                XCTAssertNotNil(service.body("prompts", promptID.uuidString.lowercased()))
                _ = try await sync.run()
                XCTAssertNil(accountNickname)
                XCTAssertNil(service.body("prompts", promptID.uuidString.lowercased()))
                XCTAssertEqual(store.machines, [])
                XCTAssertEqual(store.prompts, [])
            }
            let saved = try XCTUnwrap(states.loadSyncState())
            XCTAssertNil(saved.landedMachines)
            XCTAssertNil(saved.landedPrompts)
        }
    }

    func testRemovedMachineStaysRemovedWhenAnEarlierPushLandsAfterwards() async throws {
        for onAccount in [false, true] {
            useNewAccount()
            let store = FakeLocalStore(machines: [machine("pi")], keys: [localID])
            let sync = try AccountLocalSync(engine: engine(), store: store)
            if onAccount {
                _ = try await sync.run()
                store.putMachine(machine("renamed"))
            }
            await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
            let held = try lastPush()
            XCTAssertTrue(store.removeMachine(localID))
            _ = try await sync.run()
            XCTAssertNil(accountNickname, "on the account before: \(onAccount)")

            XCTAssertEqual(service.handle(held).status, 200)
            XCTAssertNotNil(accountNickname, "the held push landed")
            _ = try await sync.run()
            XCTAssertEqual(store.machines, [], "on the account before: \(onAccount)")
            XCTAssertNil(accountNickname, "on the account before: \(onAccount)")
        }
    }

    private func prompt(_ text: String) -> LocalPrompt {
        LocalPrompt(id: localID, title: "", text: text)
    }

    private var accountPrompt: [String: Any]? {
        service.body("prompts", localID.uuidString.lowercased())
    }

    func testPromptEditedAfterAnUnansweredPushSurvivesItsLandingLater() async throws {
        for (newer, onDesktop) in [("old", false), ("newer", false), ("newer", true)] {
            useNewAccount()
            let store = FakeLocalStore(machines: [])
            store.setPrompts([prompt("old")])
            let sync = try AccountLocalSync(engine: engine(), store: store)
            _ = try await sync.run()

            store.setPrompts([prompt("sent")])
            await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
            let held = try lastPush()
            if onDesktop {
                _ = try await sync.run()
                service.write("prompts", localID.uuidString.lowercased(), body: ["text": newer, "order": 0])
            } else {
                store.setPrompts([prompt(newer)])
            }
            _ = try await sync.run()
            XCTAssertEqual(accountPrompt?["text"] as? String, newer)

            XCTAssertEqual(service.handle(held).status, 200)
            // Changing back to the original text may leave the revision unchanged.
            // A different text advances it and the delayed write must be refused.
            if newer != "old" {
                XCTAssertEqual(accountPrompt?["text"] as? String, newer)
            }
            _ = try await sync.run()
            XCTAssertEqual(store.prompts, [prompt(newer)], "on the desktop: \(onDesktop)")
            XCTAssertEqual(accountPrompt?["text"] as? String, newer, "on the desktop: \(onDesktop)")

            // The landing is dealt with: another device's edit is taken as before.
            service.write("prompts", localID.uuidString.lowercased(), body: ["text": "from the desktop", "order": 0])
            _ = try await sync.run()
            XCTAssertEqual(store.prompts, [prompt("from the desktop")])
        }
    }

    func testOtherDeviceCanReturnToAResentPromptWithoutLosingItsEdit() async throws {
        let store = FakeLocalStore(machines: [])
        store.setPrompts([prompt("old")])
        let sync = try AccountLocalSync(engine: engine(), store: store)
        _ = try await sync.run()
        store.setPrompts([prompt("sent")])
        await syncWithFailedPush(sync, .networkConnectionLost, landing: true)
        let retry = try await sync.run()
        XCTAssertEqual(retry.conflicts, 0)
        for text in ["different", "sent"] {
            service.write("prompts", localID.uuidString.lowercased(), body: ["text": text, "order": 0])
            _ = try await sync.run()
            XCTAssertEqual(store.prompts, [prompt(text)])
            XCTAssertEqual(accountPrompt?["text"] as? String, text)
        }
    }

    func testPromptChangedOnAnotherDeviceBeforeResendIsKept() async throws {
        let store = FakeLocalStore(machines: [])
        store.setPrompts([prompt("old")])
        let sync = try AccountLocalSync(engine: engine(), store: store)
        _ = try await sync.run()
        store.setPrompts([prompt("sent")])
        await syncWithFailedPush(sync, .networkConnectionLost, landing: true)
        service.write("prompts", localID.uuidString.lowercased(), body: ["text": "elsewhere", "order": 3])
        let retry = try await sync.run()
        XCTAssertEqual(retry.conflicts, 1)
        XCTAssertEqual(store.prompts, [prompt("elsewhere")])
        XCTAssertEqual(accountPrompt?["text"] as? String, "elsewhere")
        XCTAssertEqual(accountPrompt?["order"] as? Double, 3)
    }

    func testPromptConflictSurvivesFailedPullAndRelaunch() async throws {
        for deleted in [false, true] {
            let scenarios = deleted ? [(false, false), (true, false), (true, true)] : [(false, false), (true, false)]
            for (edited, loseRetry) in scenarios {
                useNewAccount()
                let service = self.service!
                let states = InMemorySyncStateStore()
                let store = FakeLocalStore(machines: [])
                store.setPrompts([prompt("original")])
                let sync = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
                _ = try await sync.run()
                store.setPrompts([prompt("sent")])
                await syncWithFailedPush(sync, .networkConnectionLost, landing: true)
                let id = localID.uuidString.lowercased()
                service.write("prompts", id, body: deleted ? nil : ["text": "web", "order": 3])
                AccountServiceStub.handler = { request in
                    if request.method == "GET", request.path == "/v1/sync" { return .error(503, "unavailable") }
                    return service.handle(request)
                }
                do {
                    _ = try await sync.run()
                    XCTFail("expected the pull after the conflict to fail")
                } catch AccountError.refused(503, _, _, _, _) {}
                AccountServiceStub.handler = { service.handle($0) }
                if edited { store.setPrompts([prompt("later")]) }
                if loseRetry { await syncWithFailedPush(sync, .networkConnectionLost, landing: false) }
                if deleted { service.pruneTombstones() }
                let saved = try JSONEncoder().encode(XCTUnwrap(states.loadSyncState()))
                let disk = InMemorySyncStateStore(state: try JSONDecoder().decode(SyncState.self, from: saved))
                let retry = try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: disk), store: store)
                let summary = try await retry.run()
                let expected = edited ? "later" : (deleted ? nil : "web")
                XCTAssertEqual(summary.conflicts, edited ? 0 : 1)
                XCTAssertEqual(store.prompts, expected.map { [prompt($0)] } ?? [])
                XCTAssertEqual(accountPrompt?["text"] as? String, expected)
                if !deleted { XCTAssertEqual(accountPrompt?["order"] as? Double, 3) }
                let pushes = AccountServiceStub.requests.count { $0.method == "POST" }
                let settled = try await retry.run()
                XCTAssertEqual(settled.conflicts, 0)
                XCTAssertEqual(AccountServiceStub.requests.count { $0.method == "POST" }, pushes)
            }
        }
    }

    func testPromptCreateConflictDuringSecondPassKeepsAccountCopy() async throws {
        for failPull in [false, true] {
            useNewAccount()
            let service = self.service!
            let id = localID.uuidString.lowercased()
            let states = InMemorySyncStateStore()
            let store = FakeLocalStore(machines: [])
            store.setPrompts([prompt("phone")])
            func relaunched() throws -> AccountLocalSync {
                try AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states), store: store)
            }
            AccountServiceStub.handler = { request in
                if request.path == "/v1/sync" {
                    if request.method == "POST" {
                        service.write("prompts", id, body: ["text": "web", "order": 3])
                    } else if failPull, service.body("prompts", id) != nil {
                        return .error(503, "unavailable")
                    }
                }
                return service.handle(request)
            }
            do {
                let summary = try await relaunched().run()
                XCTAssertFalse(failPull)
                XCTAssertEqual(summary.conflicts, 1)
                XCTAssertEqual(store.prompts, [prompt("web")])
            } catch AccountError.refused(503, _, _, _, _) {
                XCTAssertTrue(failPull)
            }
            AccountServiceStub.handler = { service.handle($0) }
            let recovery = try await relaunched().run()
            XCTAssertEqual(recovery.conflicts, failPull ? 1 : 0)
            XCTAssertEqual(store.prompts, [prompt("web")])
            XCTAssertEqual(accountPrompt?["text"] as? String, "web")
            XCTAssertEqual(accountPrompt?["order"] as? Double, 3)
        }
    }

    func testNewerLocalPromptSurvivesAConflictWithAnUnansweredWrite() async throws {
        let store = FakeLocalStore(machines: [])
        store.setPrompts([prompt("old")])
        let sync = try AccountLocalSync(engine: engine(), store: store)
        _ = try await sync.run()
        store.setPrompts([prompt("sent")])
        await syncWithFailedPush(sync, .networkConnectionLost, landing: true)
        store.setPrompts([prompt("more recent")])
        let retry = try await sync.run()
        XCTAssertEqual(retry.conflicts, 0)
        XCTAssertEqual(store.prompts, [prompt("more recent")])
        XCTAssertEqual(accountPrompt?["text"] as? String, "more recent")
    }

    func testRemovedPromptStaysRemovedWhenAnEarlierPushLandsAfterwards() async throws {
        for onAccount in [false, true] {
            useNewAccount()
            let store = FakeLocalStore(machines: [])
            store.setPrompts([prompt("old")])
            let sync = try AccountLocalSync(engine: engine(), store: store)
            if onAccount {
                _ = try await sync.run()
                store.setPrompts([prompt("sent")])
            }
            await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
            let held = try lastPush()
            store.setPrompts([])
            _ = try await sync.run()
            XCTAssertNil(accountPrompt, "on the account before: \(onAccount)")

            XCTAssertEqual(service.handle(held).status, 200)
            if onAccount {
                XCTAssertNil(accountPrompt, "a tombstone supersedes the old revision")
            } else {
                XCTAssertNotNil(accountPrompt, "the delete found nothing; the delayed create landed")
            }
            _ = try await sync.run()
            XCTAssertEqual(store.prompts, [], "on the account before: \(onAccount)")
            XCTAssertNil(accountPrompt, "on the account before: \(onAccount)")
        }
    }

    func testAPromptsNewOrderSurvivesAnEarlierPushThatLandsAfterwards() async throws {
        for text in ["sent", "newer"] {
            useNewAccount()
            let store = FakeLocalStore(machines: [])
            store.setPrompts([prompt("old")])
            let sync = try AccountLocalSync(engine: engine(), store: store)
            _ = try await sync.run()

            store.setPrompts([prompt("sent")])
            await syncWithFailedPush(sync, .networkConnectionLost, landing: false)
            let held = try lastPush()
            store.setPrompts([prompt(text)])
            _ = try await sync.run()
            service.write("prompts", localID.uuidString.lowercased(), body: ["text": text, "order": 5])
            _ = try await sync.run()
            XCTAssertEqual(accountPrompt?["order"] as? Double, 5, "another device's order is taken, now: \(text)")

            XCTAssertEqual(service.handle(held).status, 200)
            XCTAssertEqual(accountPrompt?["order"] as? Double, 5, "a delayed write cannot reset another device's order")
            _ = try await sync.run()
            XCTAssertEqual(store.prompts, [prompt(text)])
            XCTAssertEqual(accountPrompt?["text"] as? String, text)
            XCTAssertEqual(accountPrompt?["order"] as? Double, 5, "now: \(text)")

            let pushes = AccountServiceStub.requests.count { $0.method == "POST" }
            _ = try await sync.run()
            XCTAssertEqual(AccountServiceStub.requests.count { $0.method == "POST" }, pushes, "nothing is sent again")
        }
    }

    func testStateSavedByTheReleasedAppStillLoadsAndSyncs() async throws {
        let key = SyncVoiceSettingKey.engine
        service.write("settings", key, body: ["value": "on_device"])
        let saved = """
        {"since":1,"items":[{"collection":"settings","id":"\(key)","rev":1,"updated_ms":1800000000000,\
        "deleted":false,"body":{"value":"on_device"}}],"pending":[]}
        """
        let states = InMemorySyncStateStore(state: try JSONDecoder().decode(SyncState.self, from: Data(saved.utf8)))
        let store = FakeLocalStore(machines: [], settings: [key: .string("openrouter")])
        store.syncedSettingsBaseline = [key: .string("on_device")]
        _ = try await AccountLocalSync(engine: SyncEngine(session: makeStubSession(), store: states),
                                       store: store, syncedSettingKeys: [key]).run()
        assertBothHold("openrouter", key, store)
    }

    func testFreshEngineHoldsBackVoiceSettingWritesUntilOptIn() async throws {
        let eng = try engine()
        try await eng.stage(.upsert(.setting(SyncVoiceSettingKey.engine), .setting(.string("openrouter"))))
        _ = try await eng.sync()
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.engine), "fresh engine must not push voice settings before opt-in")
        await eng.setEnabledOptInSettingKeys(Set(SyncVoiceSettingKey.all))
        _ = try await eng.sync()
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")
    }
}

/// The app's stores, in memory: machines with which secrets this device holds, prompts, and settings.
@MainActor
final class FakeLocalStore: AccountLocalStore {
    private(set) var machines: [LocalMachine]
    private(set) var prompts: [LocalPrompt] = []
    private(set) var settings: [String: SyncValue]
    private var keys: Set<UUID>
    private var passwords: Set<UUID>
    var heldMachineIDs: Set<String> = []
    var heldPromptIDs: Set<String> = []
    var syncedSettingsBaseline: [String: SyncValue] = [:]
    var retainedSyncedSettings: [String: SyncValue] = [:]

    func simulateSignOut() {
        for (k, v) in syncedSettingsBaseline { retainedSyncedSettings[k] = v }
        syncedSettingsBaseline = [:]
    }

    init(
        machines: [LocalMachine],
        keys: Set<UUID> = [],
        passwords: Set<UUID> = [],
        settings: [String: SyncValue] = [:]
    ) {
        self.machines = machines
        self.keys = keys
        self.passwords = passwords
        self.settings = settings
    }

    func stringSetting(_ key: String) -> String? {
        if case .string(let s)? = settings[key] { return s }
        return nil
    }

    func hasSecret(_ id: UUID, kind: SyncHost.AuthKind) -> Bool {
        kind == .key ? keys.contains(id) : passwords.contains(id)
    }

    func putMachine(_ machine: LocalMachine) {
        if let index = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[index] = machine
        } else {
            machines.append(machine)
        }
    }

    func moveMachine(_ id: UUID, to newID: UUID) -> Bool {
        guard let index = machines.firstIndex(where: { $0.id == id }) else { return false }
        machines[index].id = newID
        if keys.remove(id) != nil { keys.insert(newID) }
        if passwords.remove(id) != nil { passwords.insert(newID) }
        return true
    }

    func mergeMachine(_ duplicate: UUID, into kept: UUID) -> Bool {
        machines.removeAll { $0.id == duplicate }
        return true
    }

    var refuseRemoval = false
    func removeMachine(_ id: UUID) -> Bool {
        guard !refuseRemoval else { return false }
        machines.removeAll { $0.id == id }
        keys.remove(id)
        passwords.remove(id)
        return true
    }

    func setPrompts(_ prompts: [LocalPrompt]) {
        self.prompts = prompts
    }

    func setSetting(_ key: String, value: SyncValue) {
        settings[key] = value
    }

    func removeSetting(_ key: String) {
        settings.removeValue(forKey: key)
    }
}
