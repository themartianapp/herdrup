import Foundation

/// Neutral app-level Keychain access-group helper shared by device Keychain stores
/// (`KeychainAccountTokenStore`, `KeychainVoiceKeyStore`).
enum AppKeychain {
    /// `HerdrKeychainAccessGroup` in Info.plist, which xcodegen fills with
    /// `$(AppIdentifierPrefix)com.jerryfane.herdr` (`project.yml`). An unsigned simulator build
    /// has no prefix; there the group is omitted so items land in the app's default group.
    static var bundleAccessGroup: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "HerdrKeychainAccessGroup") as? String,
              !group.hasPrefix("com."), !group.hasPrefix("$(") else { return nil }
        return group
    }
}
