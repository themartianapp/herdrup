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
        XCTAssertNil(fresh.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: false))
        XCTAssertFalse(fresh.shouldStopScanningOnBackground(isScanning: true))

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
        XCTAssertNil(badUUID.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: false))

        let id = UUID()
        let blankName = DJIMicPreferences.resolve(
            enabled: true,
            savedDeviceIDRaw: "  \(id.uuidString) \n",
            savedDeviceNameRaw: "   "
        )
        XCTAssertTrue(blankName.enabled)
        XCTAssertEqual(blankName.savedDevice, DJIMicSavedDevice(id: id, name: DJIMicSavedDevice.defaultName))
        XCTAssertEqual(blankName.savedDevice?.name, "DJI Mic")
        XCTAssertEqual(blankName.savedDevice?.id, id)
    }

    func testEnableDisableRememberForgetAndPersistenceRoundTrip() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var prefs = DJIMicPreferences.load(from: defaults)
        let deviceID = UUID()
        let expectedSaved = DJIMicSavedDevice(id: deviceID, name: "DJI Mic 3 TX-f8a77d")

        prefs.setEnabled(true)
        prefs.rememberDevice(id: deviceID, name: "  DJI Mic 3 TX-f8a77d  ")
        prefs.save(to: defaults)

        var reloaded = DJIMicPreferences.load(from: defaults)
        XCTAssertTrue(reloaded.enabled)
        XCTAssertEqual(reloaded.savedDevice, expectedSaved)
        XCTAssertEqual(reloaded.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: false), expectedSaved)

        // Disabling preserves the saved device while suppressing auto-connect.
        reloaded.setEnabled(false)
        reloaded.save(to: defaults)

        var afterDisable = DJIMicPreferences.load(from: defaults)
        XCTAssertFalse(afterDisable.enabled)
        XCTAssertEqual(afterDisable.savedDevice, expectedSaved)
        XCTAssertNil(afterDisable.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: false))

        // Re-enabling restores auto-connect for the remembered device.
        afterDisable.setEnabled(true)
        afterDisable.save(to: defaults)
        XCTAssertEqual(
            afterDisable.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: false),
            expectedSaved
        )
        XCTAssertNil(
            afterDisable.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: true)
        )

        // Forgetting removes stored ID and name while leaving enabled on.
        afterDisable.forgetDevice()
        afterDisable.save(to: defaults)

        let afterForget = DJIMicPreferences.load(from: defaults)
        XCTAssertTrue(afterForget.enabled)
        XCTAssertNil(afterForget.savedDevice)
        XCTAssertNil(defaults.string(forKey: DJIMicSettingsKeys.savedDeviceID))
        XCTAssertNil(defaults.string(forKey: DJIMicSettingsKeys.savedDeviceName))
        XCTAssertNil(afterForget.foregroundDeviceToReconnect(isAlreadyConnectedOrConnecting: false))
    }

    func testBackgroundScanPolicyOnlyStopsActiveScanWhenEnabled() {
        var prefs = DJIMicPreferences(enabled: false, savedDevice: nil)
        XCTAssertFalse(prefs.shouldStopScanningOnBackground(isScanning: true))
        XCTAssertFalse(prefs.shouldStopScanningOnBackground(isScanning: false))

        prefs.setEnabled(true)
        XCTAssertTrue(prefs.shouldStopScanningOnBackground(isScanning: true))
        XCTAssertFalse(prefs.shouldStopScanningOnBackground(isScanning: false))
    }

    func testRisingEdgeTogglePolicyStateMachine() {
        XCTAssertEqual(DJIMicButtonEdge(isRecording: true), .started)
        XCTAssertEqual(DJIMicButtonEdge(isRecording: false), .stopped)

        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle, edge: .started), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied, edge: .started), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable, edge: .started), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording, edge: .started), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting, edge: .started), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing, edge: .started), .ignore)

        // Disabled composer ignores start on rising edge, but still allows stopping a hot mic.
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle, edge: .started, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied, edge: .started, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable, edge: .started, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting, edge: .started, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing, edge: .started, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording, edge: .started, composerEnabled: false), .stop)
    }

    /// Regression for P1 [1]: stopping the transmitter (1 -> 0 falling edge) stops an active recording
    /// and is a strict no-op when the composer is idle (e.g. after manual app-stop or OpenRouter 2-min cap).
    func testFallingEdgeStopsActiveRecordingAndNeverStartsDictationWhenIdle() {
        // Active recording or permission request stops on falling edge (even if composer is disabled).
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording, edge: .stopped), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording, edge: .stopped, composerEnabled: false), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting, edge: .stopped), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting, edge: .stopped, composerEnabled: false), .stop)

        // Idle, transcribing, denied, and unavailable MUST ignore falling edge — never start a new dictation!
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle, edge: .stopped), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing, edge: .stopped), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied, edge: .stopped), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable, edge: .stopped), .ignore)

        // End-to-end simulation:
        // Case A: Hardware starts recording (0 -> 1), user stops in app (-> .idle), then stops transmitter (1 -> 0).
        var dictationState: SpeechDictationState = .idle
        XCTAssertEqual(DJIMicTogglePolicy.action(for: dictationState, edge: .started), .start)
        dictationState = .recording
        // User taps Stop on screen:
        dictationState = .idle
        // User now presses DJI Mic button to stop transmitter recording (1 -> 0 falling edge):
        XCTAssertEqual(DJIMicTogglePolicy.action(for: dictationState, edge: .stopped), .ignore)
        XCTAssertEqual(dictationState, .idle)

        // Case B: OpenRouter hits 2-minute cap -> .transcribing -> .idle, then transmitter stops (1 -> 0).
        dictationState = .transcribing
        XCTAssertEqual(DJIMicTogglePolicy.action(for: dictationState, edge: .stopped), .ignore)
        dictationState = .idle
        XCTAssertEqual(DJIMicTogglePolicy.action(for: dictationState, edge: .stopped), .ignore)
    }

    /// Regression for P1 [2]: hardware link loss stops ONLY hardware-started dictation and
    /// never interrupts an unrelated touch-started dictation session.
    func testHardwareDisconnectStopsHardwareStartedSessionOnlyAndPreservesTouchStartedSession() {
        // Policy truth table for hardware-started sessions.
        XCTAssertEqual(DJIMicTogglePolicy.disconnectAction(for: .recording, startedByHardware: true), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.disconnectAction(for: .requesting, startedByHardware: true), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.disconnectAction(for: .idle, startedByHardware: true), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.disconnectAction(for: .transcribing, startedByHardware: true), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.disconnectAction(for: .denied, startedByHardware: true), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.disconnectAction(for: .unavailable, startedByHardware: true), .ignore)

        // Policy truth table for touch-started sessions: ALWAYS ignore!
        for state in [SpeechDictationState.idle, .requesting, .recording, .transcribing, .denied, .unavailable] {
            XCTAssertEqual(
                DJIMicTogglePolicy.disconnectAction(for: state, startedByHardware: false),
                .ignore,
                "Touch-started session in state \(state) must never be stopped on BLE disconnect"
            )
        }

        // End-to-end router simulation with two composers:
        // Composer A starts via DJI Mic hardware; Composer B starts via manual touch.
        var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
        let hwComposerID = UUID()
        let touchComposerID = UUID()

        var hwState: SpeechDictationState = .idle
        var hwStartedByHardware = false

        var touchState: SpeechDictationState = .recording
        let touchStartedByHardware = false

        router.register(id: hwComposerID) { event in
            switch event {
            case .buttonPressed(let edge):
                switch DJIMicTogglePolicy.action(for: hwState, edge: edge) {
                case .start:
                    hwStartedByHardware = true
                    hwState = .recording
                case .stop:
                    hwStartedByHardware = false
                    hwState = .idle
                case .ignore:
                    break
                }
            case .hardwareLinkLost:
                if DJIMicTogglePolicy.disconnectAction(for: hwState, startedByHardware: hwStartedByHardware) == .stop {
                    hwStartedByHardware = false
                    hwState = .idle
                }
            }
        }

        // Start Composer A via DJI Mic rising edge.
        XCTAssertTrue(router.dispatchButtonPress(.started))
        XCTAssertEqual(hwState, .recording)
        XCTAssertTrue(hwStartedByHardware)

        // Register Composer B (touch-started) on top of Composer A.
        router.register(id: touchComposerID) { event in
            if case .hardwareLinkLost = event,
               DJIMicTogglePolicy.disconnectAction(for: touchState, startedByHardware: touchStartedByHardware) == .stop {
                touchState = .idle
            }
        }

        // BLE link drops: broadcasts to all registered composers.
        // Composer A (hardware-started) MUST stop; Composer B (touch-started) MUST stay recording!
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 2)
        XCTAssertEqual(hwState, .idle)
        XCTAssertFalse(hwStartedByHardware)
        XCTAssertEqual(touchState, .recording)
    }

    func testTargetRouterPrecedenceFallbackAndNoOpWhenEmpty() {
        var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
        XCTAssertNil(router.activeTargetID)
        XCTAssertFalse(router.dispatchButtonPress(.started))
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 0)

        let chatID = UUID()
        let gramID = UUID()
        let topicID = UUID()
        var hits: [String] = []

        router.register(id: chatID) { event in hits.append("chat-v1:\(event)") }
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertTrue(router.dispatchButtonPress(.started))
        XCTAssertEqual(hits, ["chat-v1:buttonPressed(HerdrKit.DJIMicButtonEdge.started)"])

        // New active composer takes precedence.
        router.register(id: gramID) { event in hits.append("gram:\(event)") }
        XCTAssertEqual(router.activeTargetID, gramID)
        XCTAssertTrue(router.dispatchButtonPress(.stopped))
        XCTAssertEqual(hits.count, 2)
        XCTAssertTrue(hits[1].hasPrefix("gram:buttonPressed"))

        // Updating an older composer's handler does not steal precedence.
        router.updateHandler(id: chatID) { event in hits.append("chat-v2:\(event)") }
        XCTAssertEqual(router.activeTargetID, gramID)
        XCTAssertTrue(router.dispatchButtonPress(.started))
        XCTAssertEqual(hits.count, 3)
        XCTAssertTrue(hits[2].hasPrefix("gram:buttonPressed"))

        // Re-registering chat promotes it back to top with fresh handler.
        router.register(id: chatID) { event in hits.append("chat-v3:\(event)") }
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertEqual(router.count, 2)
        XCTAssertTrue(router.dispatchButtonPress(.started))
        XCTAssertTrue(hits.last?.hasPrefix("chat-v3:buttonPressed") == true)

        // Topic opens over chat, then disappears -> falls back cleanly to chat.
        router.register(id: topicID) { event in hits.append("topic:\(event)") }
        XCTAssertEqual(router.activeTargetID, topicID)
        XCTAssertTrue(router.dispatchButtonPress(.started))
        XCTAssertTrue(hits.last?.hasPrefix("topic:buttonPressed") == true)
        router.unregister(id: topicID)
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertTrue(router.dispatchButtonPress(.stopped))
        XCTAssertTrue(hits.last?.hasPrefix("chat-v3:buttonPressed") == true)

        // Unregistering remaining composers returns to clean no-op.
        router.unregister(id: chatID)
        XCTAssertEqual(router.activeTargetID, gramID)
        router.unregister(id: gramID)
        XCTAssertNil(router.activeTargetID)
        XCTAssertEqual(router.count, 0)
        XCTAssertFalse(router.dispatchButtonPress(.started))
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 0)
    }

    /// Regression for Round 2 P1 [1] & [2]:
    /// - Pane activity (`isPaneActive`) and modal/sheet cover (`isCoveredByModal`) are strictly separate.
    /// - Opening Prompt History or a Topic sheet flips `isCoveredByModal` `false -> true` while `isPaneActive`
    ///   stays `true`: DJI Mic hardware target unregisters (blocking hardware starts behind the sheet),
    ///   touch-started dictation is NOT cancelled, and Topic sheet presentation (`presents: isPaneActive`)
    ///   is unaffected and does not self-dismiss.
    func testModalCoverBlocksHardwareTriggerWithoutCancellingDictationOrDismissingTopicSheet() {
        var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
        let composerID = UUID()

        var isPaneActive = true
        let isSceneActive = true
        var isCoveredByModal = false
        var touchDictationState: SpeechDictationState = .recording
        var hardwareStartCount = 0

        func syncRegistration() {
            if DJIMicTogglePolicy.isHardwareTargetEligible(
                isPaneActive: isPaneActive,
                isSceneActive: isSceneActive,
                isCoveredByModal: isCoveredByModal
            ) {
                router.register(id: composerID) { event in
                    if case .buttonPressed(.started) = event {
                        hardwareStartCount += 1
                    }
                }
            } else {
                router.unregister(id: composerID)
            }
        }

        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)

        // User opens Prompt History or Topic "Select Text" sheet over the active pane:
        // `isPaneActive` remains `true` (so Topic `.chatSheets(presents: isPaneActive)` stays open),
        // dictation cancellation policy stays `false` (touch-started OpenRouter dictation survives),
        // and hardware eligibility flips `false` (unregistering DJI Mic target).
        isCoveredByModal = true
        XCTAssertTrue(isPaneActive, "Local modal sheet must never flip pane/Topics isActive to false")
        XCTAssertFalse(
            DJIMicTogglePolicy.shouldCancelDictation(isPaneActive: isPaneActive, isSceneActive: isSceneActive),
            "Covering a pane with a modal sheet must not cancel touch-started dictation"
        )
        syncRegistration()
        XCTAssertNil(router.activeTargetID, "Covered composer must unregister from DJI Mic hardware routing")
        XCTAssertFalse(router.dispatchButtonPress(.started), "Hardware press behind a modal sheet must be ignored")
        XCTAssertEqual(hardwareStartCount, 0)
        XCTAssertEqual(touchDictationState, .recording)

        // Dismissing the modal sheet restores hardware eligibility without disturbing dictation.
        isCoveredByModal = false
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)
        XCTAssertTrue(router.dispatchButtonPress(.started))
        XCTAssertEqual(hardwareStartCount, 1)

        // Actually leaving the pane (`isPaneActive = false`) DOES cancel dictation and unregister hardware.
        isPaneActive = false
        if DJIMicTogglePolicy.shouldCancelDictation(isPaneActive: isPaneActive, isSceneActive: isSceneActive) {
            touchDictationState = .idle
        }
        syncRegistration()
        XCTAssertEqual(touchDictationState, .idle)
        XCTAssertNil(router.activeTargetID)
        XCTAssertTrue(DJIMicTogglePolicy.shouldCancelDictation(isPaneActive: true, isSceneActive: false))
        XCTAssertFalse(
            DJIMicTogglePolicy.isHardwareTargetEligible(
                isPaneActive: true,
                isSceneActive: false,
                isCoveredByModal: false
            )
        )
    }

    /// Regression for Round 2 P1 [4]: root browser approval (`WebAccessApprovals`) and device approval
    /// (`PairApprovals`) sheets must feed `chatCoveredAbove` so a DJI Mic press never starts dictation
    /// behind an open approval sheet.
    func testRootApprovalSheetsBlockHardwareEligibility() {
        // Baseline: nothing presented at root -> not covered, hardware eligible.
        let baselineCovered = DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false,
            hasInviteFailure: false,
            hasPendingPairing: false,
            hasPairingFailure: false,
            accountScreenVisible: false,
            hasPendingWebApproval: false,
            hasPendingPairApproval: false,
            hasAccountNotice: false
        )
        XCTAssertFalse(baselineCovered)
        XCTAssertTrue(
            DJIMicTogglePolicy.isHardwareTargetEligible(
                isPaneActive: true,
                isSceneActive: true,
                isCoveredByModal: baselineCovered
            )
        )

        // Root browser approval sheet ("Approve a browser?") covers Chat / Gram / Topics.
        let webApprovalCovered = DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false,
            hasInviteFailure: false,
            hasPendingPairing: false,
            hasPairingFailure: false,
            accountScreenVisible: false,
            hasPendingWebApproval: true,
            hasPendingPairApproval: false,
            hasAccountNotice: false
        )
        XCTAssertTrue(webApprovalCovered)
        XCTAssertFalse(
            DJIMicTogglePolicy.isHardwareTargetEligible(
                isPaneActive: true,
                isSceneActive: true,
                isCoveredByModal: webApprovalCovered
            )
        )

        // Root device pair approval sheet ("Pair <device>?") covers Chat / Gram / Topics.
        let pairApprovalCovered = DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false,
            hasInviteFailure: false,
            hasPendingPairing: false,
            hasPairingFailure: false,
            accountScreenVisible: false,
            hasPendingWebApproval: false,
            hasPendingPairApproval: true,
            hasAccountNotice: false
        )
        XCTAssertTrue(pairApprovalCovered)
        XCTAssertFalse(
            DJIMicTogglePolicy.isHardwareTargetEligible(
                isPaneActive: true,
                isSceneActive: true,
                isCoveredByModal: pairApprovalCovered
            )
        )

        // Root account notice, invite, invite failure, pairing, and pairing failure also cover root.
        XCTAssertTrue(DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false, hasInviteFailure: false, hasPendingPairing: false, hasPairingFailure: false,
            accountScreenVisible: false, hasPendingWebApproval: false, hasPendingPairApproval: false, hasAccountNotice: true
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: true, hasInviteFailure: false, hasPendingPairing: false, hasPairingFailure: false,
            accountScreenVisible: true, hasPendingWebApproval: false, hasPendingPairApproval: false, hasAccountNotice: false
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false, hasInviteFailure: true, hasPendingPairing: false, hasPairingFailure: false,
            accountScreenVisible: true, hasPendingWebApproval: false, hasPendingPairApproval: false, hasAccountNotice: false
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false, hasInviteFailure: false, hasPendingPairing: true, hasPairingFailure: false,
            accountScreenVisible: true, hasPendingWebApproval: false, hasPendingPairApproval: false, hasAccountNotice: false
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false, hasInviteFailure: false, hasPendingPairing: false, hasPairingFailure: true,
            accountScreenVisible: true, hasPendingWebApproval: false, hasPendingPairApproval: false, hasAccountNotice: false
        ))

        // While the account screen itself is visible (already covered by Settings' own cover),
        // root approval sheets stand back cleanly.
        XCTAssertFalse(DJIMicTogglePolicy.isRootCoveredByModal(
            hasPendingInvite: false, hasInviteFailure: false, hasPendingPairing: false, hasPairingFailure: false,
            accountScreenVisible: true, hasPendingWebApproval: true, hasPendingPairApproval: true, hasAccountNotice: true
        ))
    }
}
