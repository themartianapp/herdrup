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

    func testPressTogglePolicyStateMachine() {
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable), .start)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing), .ignore)

        // A disabled composer never starts, but a press still stops a hot mic.
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .idle, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .denied, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .unavailable, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .transcribing, composerEnabled: false), .ignore)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .recording, composerEnabled: false), .stop)
        XCTAssertEqual(DJIMicTogglePolicy.action(for: .requesting, composerEnabled: false), .stop)
    }

    /// The owner's report (2026-12-13): after a session HerdrUp ended without the transmitter, the
    /// next press only vibrated the mic. Its recording bit was still set, so that press arrived as
    /// a falling edge, which used to be ignored while idle. Each press now toggles.
    func testPressAfterASessionHerdrUpEndedStartsDictation() {
        var state: SpeechDictationState = .idle
        func press() -> DJIMicToggleAction {
            DJIMicTogglePolicy.resolve(event: .buttonPressed, state: state, startedByHardware: true)
        }

        // Case A: a press starts (bit 0 -> 1), the reader taps Stop on screen, then presses (1 -> 0).
        XCTAssertEqual(press(), .start)
        state = .recording
        state = .idle
        XCTAssertEqual(press(), .start)
        state = .recording
        XCTAssertEqual(press(), .stop)

        // Case B: the 2-minute cap ends the session (.transcribing -> .idle) with the bit still set.
        state = .transcribing
        XCTAssertEqual(press(), .ignore)
        state = .idle
        XCTAssertEqual(press(), .start)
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
            case .buttonPressed:
                switch DJIMicTogglePolicy.action(for: hwState) {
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

        // Start Composer A via a DJI Mic press.
        XCTAssertTrue(router.dispatchButtonPress())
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
        XCTAssertFalse(router.dispatchButtonPress())
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 0)

        let chatID = UUID()
        let gramID = UUID()
        let topicID = UUID()
        var hits: [String] = []

        router.register(id: chatID) { event in hits.append("chat-v1:\(event)") }
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(hits, ["chat-v1:buttonPressed"])

        // New active composer takes precedence.
        router.register(id: gramID) { event in hits.append("gram:\(event)") }
        XCTAssertEqual(router.activeTargetID, gramID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(hits.count, 2)
        XCTAssertTrue(hits[1].hasPrefix("gram:buttonPressed"))

        // Updating an older composer's handler does not steal precedence.
        router.updateHandler(id: chatID) { event in hits.append("chat-v2:\(event)") }
        XCTAssertEqual(router.activeTargetID, gramID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(hits.count, 3)
        XCTAssertTrue(hits[2].hasPrefix("gram:buttonPressed"))

        // Re-registering chat promotes it back to top with fresh handler.
        router.register(id: chatID) { event in hits.append("chat-v3:\(event)") }
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertEqual(router.count, 2)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertTrue(hits.last?.hasPrefix("chat-v3:buttonPressed") == true)

        // Topic opens over chat, then disappears -> falls back cleanly to chat.
        router.register(id: topicID) { event in hits.append("topic:\(event)") }
        XCTAssertEqual(router.activeTargetID, topicID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertTrue(hits.last?.hasPrefix("topic:buttonPressed") == true)
        router.unregister(id: topicID)
        XCTAssertEqual(router.activeTargetID, chatID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertTrue(hits.last?.hasPrefix("chat-v3:buttonPressed") == true)

        // Unregistering remaining composers returns to clean no-op.
        router.unregister(id: chatID)
        XCTAssertEqual(router.activeTargetID, gramID)
        router.unregister(id: gramID)
        XCTAssertNil(router.activeTargetID)
        XCTAssertEqual(router.count, 0)
        XCTAssertFalse(router.dispatchButtonPress())
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 0)
    }

    /// Regression for Round 2 P1 [1] & [2] + Round 3 P1 [1]:
    /// - Pane activity (`isPaneActive`) and modal/sheet cover (`isCoveredByModal`) are strictly separate.
    /// - When idle, opening Prompt History or a Topic sheet unregisters the composer so a hardware press
    ///   cannot start dictation behind the sheet and never blocks a modal's own composer.
    /// - When dictation is already active (`.requesting` or `.recording`), opening a modal cover does NOT
    ///   cancel dictation AND keeps the composer registered so transmitter Stop (`.stopped`) and
    ///   `.hardwareLinkLost` still stop the live session; once dictation leaves `.requesting`/`.recording`
    ///   while still covered, it unregisters immediately.
    func testModalCoverBlocksIdleStartWhileKeepingActiveDictationStoppableAndLinkLossAware() {
        // 1. Policy truth table for `shouldRegisterHardwareTarget`.
        for state in [SpeechDictationState.idle, .requesting, .recording, .transcribing, .denied, .unavailable] {
            XCTAssertTrue(
                DJIMicTogglePolicy.shouldRegisterHardwareTarget(
                    isPaneActive: true,
                    isSceneActive: true,
                    isCoveredByModal: false,
                    dictationState: state
                ),
                "Uncovered active composer in state \(state) should be registered"
            )
            XCTAssertFalse(
                DJIMicTogglePolicy.shouldRegisterHardwareTarget(
                    isPaneActive: false,
                    isSceneActive: true,
                    isCoveredByModal: false,
                    dictationState: state
                ),
                "Backgrounded pane in state \(state) must never be registered"
            )
            XCTAssertFalse(
                DJIMicTogglePolicy.shouldRegisterHardwareTarget(
                    isPaneActive: true,
                    isSceneActive: false,
                    isCoveredByModal: false,
                    dictationState: state
                ),
                "Inactive scene in state \(state) must never be registered"
            )
        }

        // Covered by modal: ONLY `.requesting` and `.recording` stay registered.
        XCTAssertTrue(DJIMicTogglePolicy.shouldRegisterHardwareTarget(
            isPaneActive: true, isSceneActive: true, isCoveredByModal: true, dictationState: .requesting
        ))
        XCTAssertTrue(DJIMicTogglePolicy.shouldRegisterHardwareTarget(
            isPaneActive: true, isSceneActive: true, isCoveredByModal: true, dictationState: .recording
        ))
        for inactiveState in [SpeechDictationState.idle, .transcribing, .denied, .unavailable] {
            XCTAssertFalse(
                DJIMicTogglePolicy.shouldRegisterHardwareTarget(
                    isPaneActive: true,
                    isSceneActive: true,
                    isCoveredByModal: true,
                    dictationState: inactiveState
                ),
                "Covered composer in state \(inactiveState) must unregister immediately"
            )
        }

        // 2. Policy truth table for `resolve(..., isCoveredByModal: true)`:
        // A press never starts behind a modal; a press and link loss still stop active dictation.
        for startable in [SpeechDictationState.idle, .denied, .unavailable] {
            XCTAssertEqual(
                DJIMicTogglePolicy.resolve(
                    event: .buttonPressed,
                    state: startable,
                    startedByHardware: false,
                    isCoveredByModal: true
                ),
                .ignore,
                "A press behind a modal must never start dictation from \(startable)"
            )
        }
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .buttonPressed,
                state: .recording,
                startedByHardware: true,
                isCoveredByModal: true
            ),
            .stop
        )
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .buttonPressed,
                state: .requesting,
                startedByHardware: true,
                isCoveredByModal: true
            ),
            .stop
        )
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .hardwareLinkLost,
                state: .recording,
                startedByHardware: true,
                isCoveredByModal: true
            ),
            .stop
        )
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .hardwareLinkLost,
                state: .requesting,
                startedByHardware: true,
                isCoveredByModal: true
            ),
            .stop
        )
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .hardwareLinkLost,
                state: .recording,
                startedByHardware: false,
                isCoveredByModal: true
            ),
            .ignore,
            "Touch-started dictation behind a modal must not be cancelled by BLE link loss"
        )

        // 3. End-to-end router simulation of active hardware dictation + Prompt History modal cover.
        var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
        let composerID = UUID()

        var isPaneActive = true
        let isSceneActive = true
        var isCoveredByModal = false
        var dictationState: SpeechDictationState = .idle
        var startedByHardware = false
        var startCount = 0
        var stopCount = 0

        func makeHandler(covered: Bool) -> (DJIMicTargetEvent) -> Void {
            { event in
                switch DJIMicTogglePolicy.resolve(
                    event: event,
                    state: dictationState,
                    startedByHardware: startedByHardware,
                    composerEnabled: true,
                    isCoveredByModal: covered
                ) {
                case .start:
                    startCount += 1
                    startedByHardware = true
                    dictationState = .recording
                case .stop:
                    stopCount += 1
                    startedByHardware = false
                    dictationState = .idle
                case .ignore:
                    break
                }
            }
        }

        func syncRegistration() {
            if DJIMicTogglePolicy.shouldRegisterHardwareTarget(
                isPaneActive: isPaneActive,
                isSceneActive: isSceneActive,
                isCoveredByModal: isCoveredByModal,
                dictationState: dictationState
            ) {
                if router.activeTargetID == composerID {
                    router.updateHandler(id: composerID, handler: makeHandler(covered: isCoveredByModal))
                } else {
                    router.register(id: composerID, handler: makeHandler(covered: isCoveredByModal))
                }
            } else {
                router.unregister(id: composerID)
            }
        }

        // Case A: Idle + covered -> unregistered and cannot start behind modal.
        isCoveredByModal = true
        syncRegistration()
        XCTAssertNil(router.activeTargetID)
        XCTAssertFalse(router.dispatchButtonPress())
        XCTAssertEqual(startCount, 0)

        // Dismiss modal -> registers and starts hardware dictation.
        isCoveredByModal = false
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(dictationState, .recording)
        XCTAssertTrue(startedByHardware)
        XCTAssertEqual(startCount, 1)

        // Case B: Open Prompt History while `.recording`:
        // - Does NOT cancel dictation
        // - Composer STAYS registered
        // - Pressing Stop on transmitter (`.stopped`) stops & transcribes cleanly
        // - Leaving `.recording` unregisters immediately while still covered so next `.started` is dropped!
        isCoveredByModal = true
        XCTAssertFalse(DJIMicTogglePolicy.shouldCancelDictation(isPaneActive: isPaneActive, isSceneActive: isSceneActive))
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID, "Active recording must stay registered behind a modal cover")
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(stopCount, 1)
        XCTAssertEqual(dictationState, .idle)
        XCTAssertFalse(startedByHardware)
        syncRegistration()
        XCTAssertNil(router.activeTargetID, "Once stopped while still covered, composer must unregister immediately")
        XCTAssertFalse(router.dispatchButtonPress(), "A later press while still covered must not start")
        XCTAssertEqual(startCount, 1)

        // Case C: Hardware dictation in `.requesting` when modal opens + `.hardwareLinkLost` stops cleanly.
        isCoveredByModal = false
        syncRegistration()
        dictationState = .requesting
        startedByHardware = true
        isCoveredByModal = true
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 1)
        XCTAssertEqual(stopCount, 2)
        XCTAssertEqual(dictationState, .idle)
        syncRegistration()
        XCTAssertNil(router.activeTargetID)

        // Case D: Touch-started dictation in `.recording` when modal opens:
        // - Survives modal cover AND survives `.hardwareLinkLost`
        // - Still stoppable via transmitter `.stopped`, then unregisters!
        dictationState = .recording
        startedByHardware = false
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)
        XCTAssertEqual(router.dispatchHardwareLinkLost(), 1)
        XCTAssertEqual(dictationState, .recording, "Touch-started dictation must survive BLE link loss behind modal")
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(dictationState, .idle)
        syncRegistration()
        XCTAssertNil(router.activeTargetID)

        // Case E: Leaving the pane (`isPaneActive = false`) cancels dictation and unregisters.
        isCoveredByModal = false
        dictationState = .recording
        syncRegistration()
        isPaneActive = false
        if DJIMicTogglePolicy.shouldCancelDictation(isPaneActive: isPaneActive, isSceneActive: isSceneActive) {
            dictationState = .idle
        }
        syncRegistration()
        XCTAssertEqual(dictationState, .idle)
        XCTAssertNil(router.activeTargetID)
    }

    /// Regression for #1244 (P1): MicButton's own Dictation alert (`showNote`) must block a press
    /// hardware starts while presented, and stop blocking immediately once dismissed even though
    /// `dictator.note` retains its previous string until the next dictation starts.
    func testDictationAlertCoverBlocksRisingEdgeUntilDismissedDespiteLingeringNote() {
        // 1. Truth table for `isModalCovered(isHardwareCovered:chatCoveredAbove:isShowingDictationAlert:)`.
        XCTAssertFalse(DJIMicTogglePolicy.isModalCovered(
            isHardwareCovered: false, chatCoveredAbove: false, isShowingDictationAlert: false
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isModalCovered(
            isHardwareCovered: true, chatCoveredAbove: false, isShowingDictationAlert: false
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isModalCovered(
            isHardwareCovered: false, chatCoveredAbove: true, isShowingDictationAlert: false
        ))
        XCTAssertTrue(DJIMicTogglePolicy.isModalCovered(
            isHardwareCovered: false, chatCoveredAbove: false, isShowingDictationAlert: true
        ))

        // 2. End-to-end MicButton lifecycle: short/failed dictation returns to `.idle` with
        //    `dictator.note != nil` and `showNote = true`.
        var router = DJIMicTargetRouter<(DJIMicTargetEvent) -> Void>()
        let composerID = UUID()

        var dictationState: SpeechDictationState = .idle
        var startedByHardware = false
        var note: String?
        var showNote = false
        var startCount = 0
        var stopCount = 0

        func currentModalCover() -> Bool {
            DJIMicTogglePolicy.isModalCovered(
                isHardwareCovered: false,
                chatCoveredAbove: false,
                isShowingDictationAlert: showNote
            )
        }

        func makeHandler(covered: Bool) -> (DJIMicTargetEvent) -> Void {
            { event in
                switch DJIMicTogglePolicy.resolve(
                    event: event,
                    state: dictationState,
                    startedByHardware: startedByHardware,
                    composerEnabled: true,
                    isCoveredByModal: covered
                ) {
                case .start:
                    startCount += 1
                    startedByHardware = true
                    dictationState = .recording
                case .stop:
                    stopCount += 1
                    startedByHardware = false
                    dictationState = .idle
                case .ignore:
                    break
                }
            }
        }

        func syncRegistration() {
            let covered = currentModalCover()
            if DJIMicTogglePolicy.shouldRegisterHardwareTarget(
                isPaneActive: true,
                isSceneActive: true,
                isCoveredByModal: covered,
                dictationState: dictationState
            ) {
                if router.activeTargetID == composerID {
                    router.updateHandler(id: composerID, handler: makeHandler(covered: covered))
                } else {
                    router.register(id: composerID, handler: makeHandler(covered: covered))
                }
            } else {
                router.unregister(id: composerID)
            }
        }

        // Initial uncovered state registers and accepts a press to start.
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(startCount, 1)
        XCTAssertEqual(dictationState, .recording)

        // Dictation ends too short: returns to `.idle`, sets `note`, and presents Dictation alert (`showNote = true`).
        dictationState = .idle
        startedByHardware = false
        note = "Speech was too short."
        showNote = (note != nil)
        syncRegistration()

        XCTAssertNil(router.activeTargetID, "Idle composer with open Dictation alert must unregister")
        XCTAssertFalse(router.dispatchButtonPress(), "A press while the Dictation alert is open must not start")
        XCTAssertEqual(startCount, 1)

        // Even if resolved directly against the policy while `showNote == true`, a press is ignored.
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .buttonPressed,
                state: .idle,
                startedByHardware: false,
                composerEnabled: true,
                isCoveredByModal: currentModalCover()
            ),
            .ignore
        )

        // If dictation were active while `showNote == true`, Stop and link loss still work.
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .buttonPressed,
                state: .recording,
                startedByHardware: true,
                composerEnabled: true,
                isCoveredByModal: currentModalCover()
            ),
            .stop
        )
        XCTAssertEqual(
            DJIMicTogglePolicy.resolve(
                event: .hardwareLinkLost,
                state: .recording,
                startedByHardware: true,
                composerEnabled: true,
                isCoveredByModal: currentModalCover()
            ),
            .stop
        )

        // User taps OK to dismiss the alert: `showNote` flips `false`, while `note` STILL lingers non-nil!
        showNote = false
        XCTAssertNotNil(note, "Lingering dictator.note must not keep the composer blocked after alert dismissal")
        syncRegistration()
        XCTAssertEqual(router.activeTargetID, composerID)
        XCTAssertTrue(router.dispatchButtonPress())
        XCTAssertEqual(startCount, 2)
        XCTAssertEqual(dictationState, .recording)
        XCTAssertEqual(stopCount, 0)
    }
}
