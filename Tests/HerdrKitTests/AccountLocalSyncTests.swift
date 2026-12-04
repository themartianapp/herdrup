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

    func testVoiceSettingsStayDisabledWhenFeatureGateIsOff() async throws {
        // Live AccountService v0.6.0 does not advertise `voice_settings`: syncedSettingKeys is empty.
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.openRouter.rawValue),
            SyncVoiceSettingKey.openRouterModel: .string("google/gemini-3.8-flash"),
            SyncVoiceSettingKey.dictionary: .string("herdr-app"),
        ])
        let summary = try await AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: []).run()
        XCTAssertTrue(summary.rejected.isEmpty)
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.engine))
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.openRouterModel))
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.dictionary))
    }

    func testVoiceSettingsEditedDuringSyncSurviveAndPushNext() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        service.write("settings", SyncVoiceSettingKey.dictionary, body: ["value": "initial"])
        let store = FakeLocalStore(machines: [])
        let sync = try AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: voiceKeys)
        _ = try await sync.run()
        XCTAssertEqual(store.settings[SyncVoiceSettingKey.dictionary], .string("initial"))

        // Another device updates the dictionary while this device's pull is slow; local edit during pull wins.
        service.write("settings", SyncVoiceSettingKey.dictionary, body: ["value": "from-other-device"])
        pullDelay = 0.8
        let loop = AccountSyncLoop { _ = try? await sync.run() }
        loop.request()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(loop.isRunning)
        store.setSetting(SyncVoiceSettingKey.dictionary, value: .string("my-local-vocab"))
        loop.request()
        await loop.waitUntilIdle()

        XCTAssertEqual(store.settings[SyncVoiceSettingKey.dictionary], .string("my-local-vocab"))
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.dictionary)?["value"] as? String, "my-local-vocab")
    }

    func testVoiceDictionaryWithAPIKeyIsRefusedAndNeverSent() async throws {
        let voiceKeys = Set(SyncVoiceSettingKey.all)
        let store = FakeLocalStore(machines: [], settings: [
            SyncVoiceSettingKey.engine: .string(VoiceEngine.openRouter.rawValue),
            SyncVoiceSettingKey.openRouterModel: .string("google/gemini-3.5-flash-lite"),
            SyncVoiceSettingKey.dictionary: .string("herdr-app, sk-or-v1-0123456789abcdef0123456789abcdef"),
        ])
        let summary = try await AccountLocalSync(engine: engine(), store: store, syncedSettingKeys: voiceKeys).run()
        XCTAssertEqual(summary.rejected.count, 1)
        XCTAssertTrue(summary.rejected[0].contains("Voice dictionary"))
        XCTAssertNil(service.body("settings", SyncVoiceSettingKey.dictionary), "secret-like dictionary must never leave device")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.engine)?["value"] as? String, "openrouter")
        XCTAssertEqual(service.body("settings", SyncVoiceSettingKey.openRouterModel)?["value"] as? String, "google/gemini-3.5-flash-lite")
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
    var heldSettingKeys: Set<String> = []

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

    func removeMachine(_ id: UUID) -> Bool {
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
}
