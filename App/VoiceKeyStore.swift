import Combine
import Foundation
import HerdrKit
import Security

/// iCloud Keychain store for the user's BYOK OpenRouter API key.
///
/// Stores the key as a synchronizable iCloud Keychain item (`kSecAttrSynchronizable = true`,
/// `kSecAttrAccessibleAfterFirstUnlock`) so it syncs automatically across the user's Apple devices
/// signed into the same Apple Account while never touching HerdrUp servers. Existing device-local
/// items (`kSecAttrSynchronizable = false`) migrate one-way on read/write, and environments where
/// iCloud Keychain is unavailable (such as unsigned simulator builds) fall back cleanly to
/// device-local storage (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
struct KeychainVoiceKeyStore: VoiceKeyBackend {
    var service = "dev.herdr.voice"
    var account = "openrouter-api-key"
    var accessGroup: String? = AppKeychain.bundleAccessGroup

    private func baseQuery(synchronizable: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? (kCFBooleanTrue as Any) : (kCFBooleanFalse as Any),
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private func mapStatus(_ status: OSStatus, synchronizable: Bool) -> VoiceKeyBackendError {
        if synchronizable && Self.isSynchronizableUnavailable(status) {
            return .synchronizableUnavailable(status: status)
        }
        return .storageFailure(status: status)
    }

    static func isSynchronizableUnavailable(_ status: OSStatus) -> Bool {
        switch status {
        case errSecMissingEntitlement, errSecNotAvailable, errSecUnimplemented, errSecParam:
            return true
        default:
            return false
        }
    }

    // MARK: VoiceKeyBackend

    func load(synchronizable: Bool) throws -> String? {
        var query = baseQuery(synchronizable: synchronizable)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw mapStatus(status, synchronizable: synchronizable)
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func addIfAbsent(_ key: String, synchronizable: Bool) throws -> Bool {
        let value = Data(key.utf8)
        let accessible = synchronizable
            ? kSecAttrAccessibleAfterFirstUnlock
            : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var add = baseQuery(synchronizable: synchronizable)
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = accessible
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess { return true }
        if status == errSecDuplicateItem { return false }
        throw mapStatus(status, synchronizable: synchronizable)
    }

    func save(_ key: String, synchronizable: Bool) throws {
        let value = Data(key.utf8)
        let accessible = synchronizable
            ? kSecAttrAccessibleAfterFirstUnlock
            : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let query = baseQuery(synchronizable: synchronizable)
        let attrs: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: accessible,
        ]
        let updated = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else {
            throw mapStatus(updated, synchronizable: synchronizable)
        }
        var add = query
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = accessible
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else {
            throw mapStatus(added, synchronizable: synchronizable)
        }
    }

    func delete(synchronizable: Bool) throws {
        let status = SecItemDelete(baseQuery(synchronizable: synchronizable) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw mapStatus(status, synchronizable: synchronizable)
        }
    }

    // MARK: High-level API

    func loadAPIKey() throws -> String? {
        try SynchronizableVoiceKeyStore(backend: self).loadAPIKey()
    }

    func saveAPIKey(_ key: String) throws {
        try SynchronizableVoiceKeyStore(backend: self).saveAPIKey(key)
    }

    func deleteAPIKey() throws {
        try SynchronizableVoiceKeyStore(backend: self).deleteAPIKey()
    }
}

/// Shared observable source of truth for Voice preferences across Settings and all `MicButton`
/// composers. Non-secret preferences live in `UserDefaults` (and sync via HerdrUp Account Sync
/// when signed in); the API key lives only in iCloud Keychain.
@MainActor
final class VoicePreferencesStore: ObservableObject {
    static let shared = VoicePreferencesStore()

    @Published var engine: VoiceEngine {
        didSet {
            guard !suppressPersistence else { return }
            defaults.set(engine.rawValue, forKey: VoiceSettingsKeys.engine)
        }
    }
    @Published var openRouterModel: String {
        didSet {
            guard !suppressPersistence else { return }
            defaults.set(openRouterModel, forKey: VoiceSettingsKeys.openRouterModel)
        }
    }
    @Published var dictionary: String {
        didSet {
            guard !suppressPersistence, dictionary != oldValue else { return }
            defaults.set(dictionary, forKey: VoiceSettingsKeys.dictionary)
        }
    }
    @Published private(set) var hasAPIKey: Bool

    private let defaults: UserDefaults
    private let keychain: KeychainVoiceKeyStore
    private var suppressPersistence = false

    init(defaults: UserDefaults = .standard, keychain: KeychainVoiceKeyStore = KeychainVoiceKeyStore()) {
        self.defaults = defaults
        self.keychain = keychain
        let hasKey = ((try? keychain.loadAPIKey()) ?? nil) != nil
        let resolved = VoiceConfiguration.resolve(
            engineRaw: defaults.string(forKey: VoiceSettingsKeys.engine),
            modelRaw: defaults.string(forKey: VoiceSettingsKeys.openRouterModel),
            dictionaryRaw: defaults.string(forKey: VoiceSettingsKeys.dictionary),
            hasAPIKey: hasKey
        )
        self.engine = resolved.engine
        self.openRouterModel = resolved.openRouterModel
        self.dictionary = defaults.string(forKey: VoiceSettingsKeys.dictionary) ?? ""
        self.hasAPIKey = hasKey
    }

    var configuration: VoiceConfiguration {
        VoiceConfiguration.resolve(
            engineRaw: engine.rawValue,
            modelRaw: openRouterModel,
            dictionaryRaw: dictionary,
            hasAPIKey: hasAPIKey
        )
    }

    /// Re-reads Keychain presence (for example, after iCloud Keychain delivers a key saved on
    /// another device) without overwriting the stored engine preference in `UserDefaults`.
    func refreshFromKeychain() {
        do {
            let present = try keychain.loadAPIKey() != nil
            if hasAPIKey != present {
                hasAPIKey = present
            }
        } catch {
            // Keep last known state if the Keychain is transiently unreadable (e.g. locked).
        }
    }

    /// Non-secret voice preferences explicitly saved in `UserDefaults`, ready for HerdrUp Account
    /// Sync (`SyncCollection.settings`). Absent keys indicate unset defaults so a fresh device
    /// adopts synced values instead of overwriting them. Never includes the OpenRouter API key.
    var syncedSettings: [String: SyncValue] {
        var values: [String: SyncValue] = [:]
        if let rawEngine = defaults.string(forKey: VoiceSettingsKeys.engine),
           let parsed = VoiceEngine(rawValue: rawEngine) {
            values[SyncVoiceSettingKey.engine] = .string(parsed.rawValue)
        }
        if let rawModel = defaults.string(forKey: VoiceSettingsKeys.openRouterModel) {
            values[SyncVoiceSettingKey.openRouterModel] = .string(VoiceOpenRouterPreset.resolvedModelID(rawModel))
        }
        if let rawDictionary = defaults.string(forKey: VoiceSettingsKeys.dictionary) {
            values[SyncVoiceSettingKey.dictionary] = .string(rawDictionary)
        }
        return values
    }

    /// Applies one non-secret voice setting pulled from HerdrUp Account Sync.
    func applySyncedSetting(_ key: String, value: SyncValue) {
        suppressPersistence = true
        defer { suppressPersistence = false }
        switch key {
        case SyncVoiceSettingKey.engine:
            guard case .string(let raw) = value, let parsed = VoiceEngine(rawValue: raw) else { return }
            defaults.set(parsed.rawValue, forKey: VoiceSettingsKeys.engine)
            if engine != parsed { engine = parsed }
        case SyncVoiceSettingKey.openRouterModel:
            guard case .string(let raw) = value else { return }
            let resolved = VoiceOpenRouterPreset.resolvedModelID(raw)
            defaults.set(resolved, forKey: VoiceSettingsKeys.openRouterModel)
            if openRouterModel != resolved { openRouterModel = resolved }
        case SyncVoiceSettingKey.dictionary:
            guard case .string(let raw) = value else { return }
            defaults.set(raw, forKey: VoiceSettingsKeys.dictionary)
            if dictionary != raw { dictionary = raw }
        default:
            break
        }
    }

    /// Clears one voice setting removed (tombstoned) on HerdrUp Account Sync, restoring its default
    /// without re-persisting a stale value into `UserDefaults`.
    func removeSyncedSetting(_ key: String) {
        suppressPersistence = true
        defer { suppressPersistence = false }
        switch key {
        case SyncVoiceSettingKey.engine:
            defaults.removeObject(forKey: VoiceSettingsKeys.engine)
            if engine != .onDevice { engine = .onDevice }
        case SyncVoiceSettingKey.openRouterModel:
            defaults.removeObject(forKey: VoiceSettingsKeys.openRouterModel)
            if openRouterModel != VoiceOpenRouterPreset.defaultModelID {
                openRouterModel = VoiceOpenRouterPreset.defaultModelID
            }
        case SyncVoiceSettingKey.dictionary:
            defaults.removeObject(forKey: VoiceSettingsKeys.dictionary)
            if !dictionary.isEmpty { dictionary = "" }
        default:
            break
        }
    }

    func loadAPIKey() throws -> String? {
        let key = try keychain.loadAPIKey()
        hasAPIKey = key != nil
        return key
    }

    func saveAPIKey(_ key: String) throws {
        try keychain.saveAPIKey(key)
        hasAPIKey = !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func deleteAPIKey() throws {
        try keychain.deleteAPIKey()
        hasAPIKey = false
    }
}
