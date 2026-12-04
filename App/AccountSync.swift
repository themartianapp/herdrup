import Foundation
import HerdrKit

/// The app's saved machines, prompts, and non-secret voice preferences as HerdrKit's
/// `AccountLocalSync` sees them (DESIGN #698 §5). The merge itself (host identity rule, auth kind
/// following the secret, edits made during a sync left alone) lives in HerdrKit, where it is
/// tested; this only maps `SavedHostsStore`, `SavedPromptsStore`, and `VoicePreferencesStore` onto
/// it. Secrets never move to the account: the sync only asks whether a machine secret is here,
/// a machine's secret moves with it when it takes the account's id, and the OpenRouter API key
/// syncs solely via iCloud Keychain.
@MainActor
final class SavedStoresAccountLocal: AccountLocalStore {
    private let hosts: SavedHostsStore
    private let promptStore: SavedPromptsStore
    private let voice: VoicePreferencesStore
    private let defaults: UserDefaults

    private static let hostIDsKey = "account.sync.hostIDs"
    private static let promptIDsKey = "account.sync.promptIDs"
    private static let settingsBaselineKey = "account.sync.settingsBaseline"
    private static let retainedSettingsKey = "account.sync.retainedSettings"

    init(
        hosts: SavedHostsStore,
        prompts: SavedPromptsStore,
        voice: VoicePreferencesStore,
        defaults: UserDefaults
    ) {
        self.hosts = hosts
        self.promptStore = prompts
        self.voice = voice
        self.defaults = defaults
    }

    static func forget(_ defaults: UserDefaults) {
        defaults.removeObject(forKey: hostIDsKey)
        defaults.removeObject(forKey: promptIDsKey)
        // Preserve previously synced settings as retained (not fresh local edits) across sign-out
        // so signing back in adopts newer account values instead of republishing stale settings.
        if let baselineData = defaults.data(forKey: settingsBaselineKey),
           let baseline = try? JSONDecoder().decode([String: SyncValue].self, from: baselineData),
           !baseline.isEmpty {
            var retained = decodeSettings(defaults, key: retainedSettingsKey)
            for (k, v) in baseline { retained[k] = v }
            encodeSettings(retained, into: defaults, key: retainedSettingsKey)
        }
        defaults.removeObject(forKey: settingsBaselineKey)
    }

    var machines: [LocalMachine] {
        hosts.hosts.map { saved in
            LocalMachine(id: saved.id, address: saved.host, username: saved.username, nickname: saved.nickname,
                         authKind: saved.auth == .password ? .password : .key)
        }
    }

    var prompts: [LocalPrompt] {
        promptStore.prompts.map { LocalPrompt(id: $0.id, title: $0.nickname, text: $0.text) }
    }

    var settings: [String: SyncValue] {
        voice.syncedSettings
    }

    func hasSecret(_ id: UUID, kind: SyncHost.AuthKind) -> Bool {
        hosts.hasSecret(id: id, kind: kind == .password ? .password : .key)
    }

    func putMachine(_ machine: LocalMachine) {
        hosts.applySynced(id: machine.id, host: machine.address, username: machine.username,
                          nickname: machine.nickname, authKind: machine.authKind == .password ? .password : .key)
    }

    func moveMachine(_ id: UUID, to newID: UUID) -> Bool {
        guard let saved = hosts.hosts.first(where: { $0.id == id }) else { return false }
        return hosts.adoptSyncID(saved, id: newID)
    }

    func mergeMachine(_ duplicate: UUID, into kept: UUID) -> Bool {
        guard let copy = hosts.hosts.first(where: { $0.id == duplicate }),
              let keeper = hosts.hosts.first(where: { $0.id == kept }) else { return false }
        return hosts.mergeDuplicate(copy, into: keeper)
    }

    func removeMachine(_ id: UUID) -> Bool {
        guard let saved = hosts.hosts.first(where: { $0.id == id }) else { return true }
        return hosts.delete(saved)
    }

    func setPrompts(_ prompts: [LocalPrompt]) {
        promptStore.applySynced(prompts.map { SavedPrompt(id: $0.id, nickname: $0.title, text: $0.text) })
    }

    func setSetting(_ key: String, value: SyncValue) {
        voice.applySyncedSetting(key, value: value)
    }

    func removeSetting(_ key: String) {
        voice.removeSyncedSetting(key)
    }

    var heldMachineIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.hostIDsKey) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Self.hostIDsKey) }
    }

    var heldPromptIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.promptIDsKey) ?? []) }
        set { defaults.set(newValue.sorted(), forKey: Self.promptIDsKey) }
    }

    var syncedSettingsBaseline: [String: SyncValue] {
        get { Self.decodeSettings(defaults, key: Self.settingsBaselineKey) }
        set { Self.encodeSettings(newValue, into: defaults, key: Self.settingsBaselineKey) }
    }

    var retainedSyncedSettings: [String: SyncValue] {
        get { Self.decodeSettings(defaults, key: Self.retainedSettingsKey) }
        set { Self.encodeSettings(newValue, into: defaults, key: Self.retainedSettingsKey) }
    }

    private static func decodeSettings(_ defaults: UserDefaults, key: String) -> [String: SyncValue] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: SyncValue].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func encodeSettings(_ values: [String: SyncValue], into defaults: UserDefaults, key: String) {
        if values.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let encoded = try? JSONEncoder().encode(values) {
            defaults.set(encoded, forKey: key)
        }
    }
}

/// The shares shared with this device as HerdrKit's `AccountShareSync` sees them (#700): the
/// account-bound grants, the account's shares not opened here, and the ledger kept with them.
extension SharedMachinesStore: AccountShareStore {
    var shares: [GuestAccess] { machines }
}
