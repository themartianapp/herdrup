import Foundation
import XCTest
@testable import HerdrKit

final class DJIMicPreferencesTests: XCTestCase {
    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "dev.herdr.tests.djiMic.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testDefaultsAreOffWithNoSavedDevice() {
        let fresh = DJIMicPreferences()
        XCTAssertFalse(fresh.enabled)
        XCTAssertNil(fresh.savedDevice)
        XCTAssertNil(fresh.savedDeviceID)
        XCTAssertNil(fresh.savedDeviceName)
        XCTAssertFalse(fresh.shouldAutoConnectOnForeground)
        XCTAssertEqual(fresh.foregroundAction(isAlreadyConnectedOrConnecting: false), .none)
        XCTAssertEqual(fresh.backgroundAction(isScanning: true), .none)

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let loaded = DJIMicPreferences.load(from: defaults)
        XCTAssertEqual(loaded, fresh)
        XCTAssertFalse(loaded.enabled)
        XCTAssertNil(loaded.savedDevice)
    }

    func testResolveHandlesMalformedUUIDAndBlankName() {
        let badUUID = DJIMicPreferences.resolve(
            enabled: true,
            savedDeviceIDRaw: "not-a-uuid",
            savedDeviceNameRaw: "DJI Mic 3"
        )
        XCTAssertTrue(badUUID.enabled)
        XCTAssertNil(badUUID.savedDevice)
        XCTAssertFalse(badUUID.shouldAutoConnectOnForeground)

        let id = UUID()
        let blankName = DJIMicPreferences.resolve(
            enabled: true,
            savedDeviceIDRaw: "  \(id.uuidString) \n",
            savedDeviceNameRaw: "   "
        )
        XCTAssertTrue(blankName.enabled)
        XCTAssertEqual(blankName.savedDevice, DJIMicSavedDevice(id: id, name: DJIMicSavedDevice.defaultName))
        XCTAssertEqual(blankName.savedDeviceName, "DJI Mic")
        XCTAssertEqual(blankName.savedDeviceID, id.uuidString)
    }

    func testEnableDisableRememberForgetAndPersistenceRoundTrip() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var prefs = DJIMicPreferences.load(from: defaults)
        let deviceID = UUID()

        prefs.setEnabled(true)
        prefs.rememberDevice(id: deviceID, name: "  DJI Mic 3 TX-f8a77d  ")
        prefs.save(to: defaults)

        var reloaded = DJIMicPreferences.load(from: defaults)
        XCTAssertTrue(reloaded.enabled)
        XCTAssertEqual(reloaded.savedDevice, DJIMicSavedDevice(id: deviceID, name: "DJI Mic 3 TX-f8a77d"))
        XCTAssertTrue(reloaded.shouldAutoConnectOnForeground)

        // Disabling preserves the saved device while suppressing auto-connect.
        reloaded.setEnabled(false)
        reloaded.save(to: defaults)

        var afterDisable = DJIMicPreferences.load(from: defaults)
        XCTAssertFalse(afterDisable.enabled)
        XCTAssertEqual(afterDisable.savedDevice?.id, deviceID)
        XCTAssertFalse(afterDisable.shouldAutoConnectOnForeground)
        XCTAssertEqual(afterDisable.foregroundAction(isAlreadyConnectedOrConnecting: false), .none)

        // Re-enabling restores auto-connect for the remembered device.
        afterDisable.setEnabled(true)
        afterDisable.save(to: defaults)
        XCTAssertEqual(
            afterDisable.foregroundAction(isAlreadyConnectedOrConnecting: false),
            .connectSaved(DJIMicSavedDevice(id: deviceID, name: "DJI Mic 3 TX-f8a77d"))
        )
        XCTAssertEqual(
            afterDisable.foregroundAction(isAlreadyConnectedOrConnecting: true),
            .none
        )

        // Forgetting removes stored ID and name while leaving enabled on.
        afterDisable.forgetDevice()
        afterDisable.save(to: defaults)

        let afterForget = DJIMicPreferences.load(from: defaults)
        XCTAssertTrue(afterForget.enabled)
        XCTAssertNil(afterForget.savedDevice)
        XCTAssertNil(defaults.string(forKey: DJIMicSettingsKeys.savedDeviceID))
        XCTAssertNil(defaults.string(forKey: DJIMicSettingsKeys.savedDeviceName))
        XCTAssertEqual(afterForget.foregroundAction(isAlreadyConnectedOrConnecting: false), .none)
    }

    func testBackgroundActionOnlyStopsActiveScanWhenEnabled() {
        var prefs = DJIMicPreferences(enabled: false, savedDevice: nil)
        XCTAssertEqual(prefs.backgroundAction(isScanning: true), .none)
        XCTAssertEqual(prefs.backgroundAction(isScanning: false), .none)

        prefs.setEnabled(true)
        XCTAssertEqual(prefs.backgroundAction(isScanning: true), .stopScanning)
        XCTAssertEqual(prefs.backgroundAction(isScanning: false), .none)
    }

    func testTogglePolicyStateMachine() {
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing), .ignore)

        // Disabled composer ignores start, but still allows stopping a hot mic.
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording, composerEnabled: false), .stop)
    }

    func testTargetRouterPrecedenceFallbackAndNoOpWhenEmpty() {
        var router = DJIMicTargetRouter<() -> Void>()
        XCTAssertNil(router.activeTargetID)
        XCTAssertFalse(router.dispatchToggle())

        let chatID = UUID()
        let gramID = UUID()
        let topicID = UUID()
        var hits: [String] = []

        router.register(id: chatID) { hits.append("chat-v1") }
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertTrue(router.dispatchToggle())
        XCTAssertEqual(hits, ["chat-v1"])

        // New active composer takes precedence.
        router.register(id: gramID) { hits.append("gram") }
        XCTAssertEqual(router.activeTargetID, gramID)
        XCTAssertTrue(router.dispatchToggle())
        XCTAssertEqual(hits, ["chat-v1", "gram"])

        // Updating an older composer's handler does not steal precedence.
        router.updateHandler(id: chatID) { hits.append("chat-v2") }
        XCTAssertEqual(router.activeTargetID, gramID)
        XCTAssertTrue(router.dispatchToggle())
        XCTAssertEqual(hits, ["chat-v1", "gram", "gram"])

        // Re-registering chat promotes it back to top with fresh handler.
        router.register(id: chatID) { hits.append("chat-v3") }
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertEqual(router.count, 2)
        XCTAssertTrue(router.dispatchToggle())
        XCTAssertEqual(hits, ["chat-v1", "gram", "gram", "chat-v3"])

        // Topic opens over chat, then disappears -> falls back cleanly to chat.
        router.register(id: topicID) { hits.append("topic") }
        XCTAssertEqual(router.activeTargetID, topicID)
        XCTAssertTrue(router.dispatchToggle())
        router.unregister(id: topicID)
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertTrue(router.dispatchToggle())
        XCTAssertEqual(hits, ["chat-v1", "gram", "gram", "chat-v3", "topic", "chat-v3"])

        // Unregistering remaining composers returns to clean no-op.
        router.unregister(id: chatID)
        XCTAssertEqual(router.activeTargetID, gramID)
        router.unregister(id: gramID)
        XCTAssertNil(router.activeTargetID)
        XCTAssertEqual(router.count, 0)
        XCTAssertFalse(router.dispatchToggle())
    }
}
