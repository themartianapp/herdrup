import Combine
import Foundation
import HerdrKit
import Security

/// Device-local Keychain store for the user's BYOK OpenRouter API key.
///
/// Every `OSStatus` is checked, updates happen in place, the item is never iCloud-synced
/// (`kSecAttrSynchronizable = false`), and it is readable after first unlock on this device only.
struct KeychainVoiceKeyStore {
    struct Failure: Error, CustomStringConvertible {
        let status: OSStatus
        var description: String { "the Keychain refused the OpenRouter API key (\(status))" }
    }

    var service = "dev.herdr.voice"
    var account = "openrouter-api-key"
    var accessGroup: String? = KeychainVoiceKeyStore.bundleAccessGroup

    /// `HerdrKeychainAccessGroup` in Info.plist (`$(AppIdentifierPrefix)com.jerryfane.herdr`).
    /// Unsigned simulator builds omit the prefix and fall back to the app's default group.
    static var bundleAccessGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "HerdrKeychainAccessGroup") as? String,
              !group.hasPrefix("com."), !group.hasPrefix("$(") else { return nil }
        return group
    }

    private var baseQuery: [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    func loadAPIKey() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try deleteAPIKey()
            return
        }
        let value = Data(trimmed.utf8)
        let updated = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw Failure(status: updated) }
        var add = baseQuery
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let added = SecItemAdd(add as CFDictionary, nil)
        guard added == errSecSuccess else { throw Failure(status: added) }
    }

    func deleteAPIKey() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}

/// Shared observable source of truth for Voice preferences across Settings and all `MicButton`
/// composers. Non-secret preferences live in `UserDefaults`; the API key lives only in Keychain.
@MainActor
final class VoicePreferencesStore: ObservableObject {
    static let shared = VoicePreferencesStore()

    @Published var engine: VoiceEngine {
        didSet { defaults.set(engine.rawValue, forKey: VoiceSettingsKeys.engine) }
    }
    @Published var openRouterModel: String {
        didSet { defaults.set(openRouterModel, forKey: VoiceSettingsKeys.openRouterModel) }
    }
    @Published var dictionary: String {
        didSet { defaults.set(dictionary, forKey: VoiceSettingsKeys.dictionary) }
    }
    @Published private(set) var hasAPIKey: Bool

    private let defaults: UserDefaults
    private let keychain: KeychainVoiceKeyStore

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
