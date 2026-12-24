import DJIMicKit
import HerdrKit
import Speech
import SwiftUI
import UIKit

/// Permission and the installed speech models are per device. Do not sync this switch.
enum VoicePreviewPreference {
    static let key = "voice.openRouter.livePreview"
    static var enabled: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized &&
            (UserDefaults.standard.object(forKey: key) as? Bool ?? true)
    }
}

/// Shared Settings menu-picker presentation (used by both `SettingsView` and `VoiceSettingsView`):
/// Geist `DisclosureTitle` value in `textDim` with trailing `chevron.up.chevron.down`, backed by
/// `StablePickerMenu`.
struct SettingsMenuPicker<Value: Hashable>: View {
    let title: String
    let identifier: String
    let selection: Binding<Value>
    let fallback: Value?
    let choices: [(label: String, value: Value)]

    /// `fallback`: the choice to show when `selection` holds none of `choices` (an unset or
    /// unknown stored value). Omit it when the choices cover every value `selection` can hold.
    init(
        _ title: String,
        identifier: String,
        selection: Binding<Value>,
        fallback: Value? = nil,
        choices: [(label: String, value: Value)]
    ) {
        self.title = title
        self.identifier = identifier
        self.selection = selection
        self.fallback = fallback
        self.choices = choices
    }

    var body: some View {
        StablePickerMenu(
            title,
            identifier: identifier,
            selection: selection,
            choices: choices,
            fallback: fallback
        ) { value, pressed in
            HStack(spacing: DesignTokens.Space.stackTight) {
                Text(value).font(Typography.app(DesignTokens.Text.DisclosureTitle.size))
                Image(systemName: "chevron.up.chevron.down")
                    .font(Typography.app(DesignTokens.Text.CardSubtitle.size, .medium))
            }
            .foregroundStyle(Palette.textDim)
            .opacity(pressed ? 0.2 : 1)
            .fixedSize()
        }
    }
}

/// Settings › Voice: choose between free offline on-device dictation and BYOK OpenRouter audio
/// transcription, manage the Keychain-stored OpenRouter API key, pick a model, edit the
/// personal vocabulary injected into both engines, and optionally configure a DJI Mic BLE trigger.
struct VoiceSettingsView: View {
    @ObservedObject var store: VoicePreferencesStore
    @ObservedObject var djiMic: DJIMicController = .shared
    @ObservedObject var commands: VoiceCommandCenter = .shared
    @ObservedObject var keyboard: VoiceKeyboardShortcutStore = .shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    @AppStorage(VoicePreviewPreference.key) private var wantsPreview = true
    @AppStorage(ReplySpeechSettingsKeys.voice) private var listenVoiceID = ReplySpeechVoice.defaultVoiceID
    @AppStorage(ReplySpeechSettingsKeys.speed) private var listenSpeed = ReplySpeechSpeed.defaultRate
    @State private var speechStatus = SFSpeechRecognizer.authorizationStatus()
    @State private var apiKeyDraft = ""
    @State private var loadedKeySnapshot: String?
    @State private var hasUserEditedWithoutSnapshot = false
    @State private var showKey = false
    @State private var customModelMode = false
    @State private var customModelDraft = ""
    @State private var lastLocalModelWrite: String?
    @State private var testingKey = false
    @State private var verifyTask: Task<Void, Never>?
    @State private var keyOpGeneration = 0
    @State private var keyStatus: KeyStatus?
    /// The agent whose aliases are open for editing in Voice Commands.
    @State private var aliasAgent: String?
    @State private var aliasDraft = ""
    /// Why the combination last pressed into the recorder was refused.
    @State private var shortcutProblem: VoiceKeyboardShortcut.Problem?

    private enum KeyStatus: Equatable {
        case verified(String)
        case savedEarlier(String)
        case failed(String)
    }

    private static let customMenuSentinel = "__custom__"

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader("ENGINE")
            VStack(spacing: 0) {
                engineRow(
                    .onDevice,
                    title: "On-device",
                    subtitle: "Free and offline. Uses iOS dictation with your vocabulary."
                )
                rowDivider
                engineRow(
                    .openRouter,
                    title: "OpenRouter (BYOK)",
                    subtitle: "Sends voice audio to OpenRouter with your API key and cleans up speech."
                )
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)

            if store.engine == .openRouter {
                sectionHeader("OPENROUTER")
                VStack(spacing: 0) {
                    apiKeySection
                    rowDivider
                    modelRow
                    if customModelMode {
                        rowDivider
                        customModelRow
                    }
                    rowDivider
                    livePreviewRow
                }
                .settingsGroup()
                .padding(.horizontal, DesignTokens.Space.screenInset)

                Text("Your key syncs through iCloud Keychain and is never sent to HerdrUp servers. OpenRouter and its model providers process the upload under their data policies. Unfinished recordings stay in memory until you quit. Audio is only saved to Files when you choose Save audio.")
                    .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                    .foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DesignTokens.Space.rowLead)
                    .padding(.top, DesignTokens.Space.stackMedium)
            }

            UnfinishedDictations()

            sectionHeader("LISTEN TO REPLIES")
            VStack(spacing: 0) {
                listenVoiceRow
                rowDivider
                listenSpeedRow
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)

            Text("Uses your OpenRouter key: about $0.002 per reply with Kokoro. Without a key, you can choose the free device voice for a reply.")
                .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.stackMedium)

            sectionHeader("VOCABULARY")
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                Text("Personal dictionary")
                    .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                    .foregroundStyle(Palette.text)
                TextField(
                    "herdr-app, gitmoot, TestFlight…",
                    text: $store.dictionary,
                    axis: .vertical
                )
                .font(Typography.machine(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .lineLimit(3...6)
                .accessibilityIdentifier("voice-dictionary-field")
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)

            Text("Comma or newline separated. Agent names, their aliases, and the active topic are added automatically for both engines.")
                .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.stackMedium)

            sectionHeader("KEYBOARD")
            keyboardShortcutRow
                .settingsGroup()
                .padding(.horizontal, DesignTokens.Space.screenInset)

            sectionHeader("DJI MIC")
            VStack(spacing: 0) {
                djiMicToggleRow
                if djiMic.isEnabled {
                    rowDivider
                    djiMicBackgroundToggleRow
                    rowDivider
                    djiMicStatusRow
                    rowDivider
                    djiMicActionsRow
                    ForEach(djiMic.discoveredDevices) { device in
                        rowDivider
                        djiMicDeviceRow(device)
                    }
                }
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)

            Text(djiMicFooterText)
                .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.stackMedium)

            sectionHeader("VOICE COMMANDS")
            VStack(spacing: 0) {
                if commands.agents.isEmpty {
                    Text("Connect to a machine to add aliases for its agents.")
                        .font(Typography.app(DesignTokens.Text.PillDetail.size))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, DesignTokens.Space.screenInset)
                        .padding(.vertical, DesignTokens.Space.stackLarge)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
                } else {
                    ForEach(Array(commands.agents.enumerated()), id: \.element.id) { index, agent in
                        if index > 0 { rowDivider }
                        aliasRow(agent)
                    }
                }
            }
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)

            Text("With the DJI Mic button or the keyboard shortcut, on any screen: \u{201C}open jarvis\u{201D}, or \u{201C}tell jarvis to run the tests\u{201D}. End a dictation with \u{201C}press enter\u{201D} to send it; say \u{201C}cancel\u{201D} to discard it. Aliases are other ways you say an agent\u{2019}s name, kept on this device for this machine.")
                .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, DesignTokens.Space.rowLead)
                .padding(.top, DesignTokens.Space.stackMedium)
        }
        .padding(.bottom, DesignTokens.Space.rowLead)
        .onAppear { loadInitialState() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                speechStatus = SFSpeechRecognizer.authorizationStatus()
                refreshKeyFromKeychain()
            }
        }
        .onChange(of: store.openRouterModel) { _, updated in
            if updated == lastLocalModelWrite {
                lastLocalModelWrite = nil
                return
            }
            syncModelDraft(with: updated)
        }
        .onDisappear {
            cancelPendingVerification()
            djiMic.stopScanning()
            endShortcutRecording()
        }
    }

    // MARK: - Sections

    private func engineRow(_ engine: VoiceEngine, title: String, subtitle: String) -> some View {
        Button {
            store.engine = engine
        } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    Text(title)
                        .font(Typography.app(DesignTokens.Text.DisclosureTitle.size))
                        .foregroundStyle(Palette.text)
                    Text(subtitle)
                        .font(Typography.app(DesignTokens.Text.PillDetail.size))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "checkmark")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                    .foregroundStyle(Palette.brand)
                    .frame(width: DesignTokens.Size.check, alignment: .trailing)
                    .opacity(store.engine == engine ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("voice-engine-\(engine.rawValue)")
        .accessibilityAddTraits(store.engine == engine ? .isSelected : [])
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            HStack {
                Text("API key")
                    .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                    .foregroundStyle(Palette.text)
                Spacer()
                Button(showKey ? "Hide" : "Show") {
                    showKey.toggle()
                }
                .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                .foregroundStyle(Palette.brand)
                .buttonStyle(.plain)
                .accessibilityIdentifier("voice-key-reveal")
            }

            Group {
                if showKey {
                    TextField("sk-or-v1-…", text: $apiKeyDraft)
                } else {
                    SecureField("sk-or-v1-…", text: $apiKeyDraft)
                }
            }
            .font(Typography.machine(DesignTokens.Text.PillDetail.size))
            .foregroundStyle(Palette.text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .textContentType(.password)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackMedium)
            .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous).stroke(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
            .onSubmit { verifyAndSaveKey() }
            .onChange(of: apiKeyDraft) { _, updated in
                if let snapshot = loadedKeySnapshot {
                    if updated != snapshot {
                        keyStatus = nil
                    }
                } else {
                    hasUserEditedWithoutSnapshot = true
                    keyStatus = nil
                }
            }
            .accessibilityIdentifier("voice-openrouter-key")

            HStack(spacing: DesignTokens.Space.stackLarge) {
                Button(testingKey ? "Checking…" : "Save & test") {
                    verifyAndSaveKey()
                }
                .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                .foregroundStyle(Palette.brand)
                .buttonStyle(.plain)
                .disabled(testingKey || apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("voice-key-test")

                if store.hasAPIKey || !apiKeyDraft.isEmpty {
                    Button("Clear") {
                        clearKey()
                    }
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                    .foregroundStyle(Palette.textDim)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("voice-key-clear")
                }

                Spacer()
            }

            if let keyStatus {
                HStack(alignment: .top, spacing: DesignTokens.Space.stackSmall) {
                    switch keyStatus {
                    case .verified(let detail):
                        StatusDot(.done)
                            .padding(.top, DesignTokens.Space.stackTight)
                        Text(detail)
                            .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                            .foregroundStyle(Palette.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    case .savedEarlier(let detail):
                        StatusDot(.waiting)
                            .padding(.top, DesignTokens.Space.stackTight)
                        Text(detail)
                            .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                            .foregroundStyle(Palette.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    case .failed(let message):
                        StatusDot(.died)
                            .padding(.top, DesignTokens.Space.stackTight)
                        Text(message)
                            .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                            .foregroundStyle(Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityIdentifier("voice-key-status")
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
    }

    private var modelRow: some View {
        let selectedBinding = Binding<String>(
            get: {
                if customModelMode { return Self.customMenuSentinel }
                return VoiceOpenRouterPreset.preset(for: store.openRouterModel)?.id ?? Self.customMenuSentinel
            },
            set: { picked in
                if picked == Self.customMenuSentinel {
                    customModelMode = true
                    customModelDraft = store.openRouterModel
                } else {
                    customModelMode = false
                    if store.openRouterModel != picked {
                        lastLocalModelWrite = picked
                    }
                    store.openRouterModel = picked
                    customModelDraft = picked
                }
            }
        )
        let choices: [(label: String, value: String)] =
            VoiceOpenRouterPreset.presets.map { (label: $0.name, value: $0.id) }
            + [(label: "Custom…", value: Self.customMenuSentinel)]
        let currentSubtitle = customModelMode
            ? "Blank restores \(VoiceOpenRouterPreset.defaultModelID)."
            : (VoiceOpenRouterPreset.preset(for: store.openRouterModel)?.detail ?? store.openRouterModel)

        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Text("Model")
                    .font(Typography.app(DesignTokens.Text.DisclosureTitle.size))
                    .foregroundStyle(Palette.text)
                Spacer(minLength: DesignTokens.Space.stackMedium)
                SettingsMenuPicker(
                    "Model",
                    identifier: "voice-openrouter-model",
                    selection: selectedBinding,
                    fallback: Self.customMenuSentinel,
                    choices: choices
                )
            }
            Text(currentSubtitle)
                .font(Typography.app(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
    }

    private var customModelRow: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("Custom model ID")
                .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                .foregroundStyle(Palette.textDim)
            TextField(VoiceOpenRouterPreset.defaultModelID, text: $customModelDraft)
                .font(Typography.machine(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .onChange(of: customModelDraft) { _, updated in
                    let resolved = VoiceOpenRouterPreset.resolvedModelID(updated)
                    if store.openRouterModel != resolved {
                        lastLocalModelWrite = resolved
                        store.openRouterModel = resolved
                    }
                }
                .accessibilityIdentifier("voice-custom-model-field")
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
    }

    private var listenVoiceRow: some View {
        let voiceBinding = Binding<String>(
            get: { ReplySpeechVoice.resolvedVoiceID(listenVoiceID) },
            set: { picked in
                let resolved = ReplySpeechVoice.resolvedVoiceID(picked)
                listenVoiceID = resolved
                ReplyListener.shared.voiceID = resolved
            }
        )
        let choices = ReplySpeechVoice.all.map { (label: $0.label, value: $0.id) }
        return HStack(spacing: DesignTokens.Space.stackMedium) {
            Text("Voice")
                .font(Typography.app(DesignTokens.Text.DisclosureTitle.size))
                .foregroundStyle(Palette.text)
            Spacer(minLength: DesignTokens.Space.stackMedium)
            SettingsMenuPicker(
                "Voice",
                identifier: "voice-listen-voice",
                selection: voiceBinding,
                fallback: ReplySpeechVoice.defaultVoiceID,
                choices: choices
            )
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
    }

    private var listenSpeedRow: some View {
        let speedBinding = Binding<Double>(
            get: { ReplySpeechSpeed.resolved(listenSpeed) },
            set: { picked in
                let resolved = ReplySpeechSpeed.resolved(picked)
                listenSpeed = resolved
                ReplyListener.shared.speed = resolved
            }
        )
        let choices = ReplySpeechSpeed.choices.map { (label: ReplySpeechSpeed.label(for: $0), value: $0) }
        return HStack(spacing: DesignTokens.Space.stackMedium) {
            Text("Speed")
                .font(Typography.app(DesignTokens.Text.DisclosureTitle.size))
                .foregroundStyle(Palette.text)
            Spacer(minLength: DesignTokens.Space.stackMedium)
            SettingsMenuPicker(
                "Speed",
                identifier: "voice-listen-speed",
                selection: speedBinding,
                fallback: ReplySpeechSpeed.defaultRate,
                choices: choices
            )
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
    }

    /// The voice shortcut on a hardware keyboard: tap, press the new combination, saved. While it
    /// records, Turn off and Cancel sit under it, and a refused combination says why.
    private var keyboardShortcutRow: some View {
        let recording = keyboard.isRecording
        let value = recording ? "Press keys\u{2026}" : (keyboard.shortcut?.displayString ?? "Off")
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Button {
                if recording { endShortcutRecording() } else { beginShortcutRecording() }
            } label: {
                HStack(spacing: DesignTokens.Space.stackMedium) {
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                        Text("Keyboard shortcut")
                            .font(Typography.app(DesignTokens.Text.DisclosureTitle.size, DesignTokens.Text.DisclosureTitle.weight))
                            .foregroundStyle(Palette.text)
                        Text("Press it to start a voice command or dictation, and again to finish.")
                            .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                            .foregroundStyle(Palette.textDim)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: DesignTokens.Space.stackMedium)
                    Text(value)
                        .font(Typography.machine(DesignTokens.Text.DisclosureTitle.size))
                        .foregroundStyle(recording ? Palette.brand : Palette.textDim)
                        .lineLimit(1)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Keyboard shortcut")
            .accessibilityValue(value)
            .accessibilityHint(recording ? "Press the new combination on the keyboard" : "Records a new combination")
            .accessibilityIdentifier("voice-keyboard-shortcut")

            if recording {
                Text(shortcutProblem?.message ?? "Press the new combination. It needs \u{2318}, \u{2325} or \u{2303}; Esc cancels.")
                    .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
                    .foregroundStyle(shortcutProblem == nil ? Palette.textDim : Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("voice-keyboard-shortcut-hint")
                HStack(spacing: DesignTokens.Space.stackLarge) {
                    if keyboard.shortcut != nil {
                        Button("Turn off") {
                            keyboard.set(nil)
                            endShortcutRecording()
                        }
                        .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                        .foregroundStyle(Palette.brand)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("voice-keyboard-shortcut-off")
                    }
                    Button("Cancel") { endShortcutRecording() }
                        .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                        .foregroundStyle(Palette.textDim)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("voice-keyboard-shortcut-cancel")
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
        .background {
            if recording {
                VoiceShortcutRecorder(
                    onPress: recordShortcut,
                    onEscape: { endShortcutRecording() },
                    // Focus moved elsewhere (a field was tapped): stop waiting for keys.
                    onFocusLost: { DispatchQueue.main.async { endShortcutRecording() } }
                )
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
            }
        }
    }

    private var livePreviewRow: some View {
        Toggle(isOn: Binding(
            get: { wantsPreview && speechStatus == .authorized },
            set: { enabled in
                wantsPreview = enabled
                guard enabled else { return }
                if speechStatus == .notDetermined {
                    SFSpeechRecognizer.requestAuthorization { status in
                        Task { @MainActor in speechStatus = status }
                    }
                } else if speechStatus == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
        )) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text("Live preview")
                    .font(Typography.app(DesignTokens.Text.DisclosureTitle.size, DesignTokens.Text.DisclosureTitle.weight))
                    .foregroundStyle(Palette.text)
                Text(speechStatus == .denied ? "Enable Speech Recognition in iOS Settings to see words as you speak."
                     : "Preview on this device when supported. Use now keeps the words without uploading. Stop sends audio to OpenRouter for cleanup.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(speechStatus == .restricted)
        .toggleStyle(.herdrSwitch)
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .accessibilityIdentifier("voice-live-preview")
    }

    private var djiMicToggleRow: some View {
        Toggle(
            isOn: Binding(
                get: { djiMic.isEnabled },
                set: { djiMic.setEnabled($0) }
            )
        ) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text("DJI Mic button")
                    .font(Typography.app(DesignTokens.Text.DisclosureTitle.size, DesignTokens.Text.DisclosureTitle.weight))
                    .foregroundStyle(Palette.text)
                Text("Press the mic button to start or stop dictation, or to give a voice command.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.herdrSwitch)
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
        .accessibilityIdentifier("voice-dji-mic-toggle")
    }

    /// Opt-in, off by default, and only offered while DJI Mic is on.
    private var djiMicBackgroundToggleRow: some View {
        Toggle(
            isOn: Binding(
                get: { djiMic.preferences.backgroundListening },
                set: { djiMic.setBackgroundListening($0) }
            )
        ) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text("Keep listening in background")
                    .font(Typography.app(DesignTokens.Text.DisclosureTitle.size, DesignTokens.Text.DisclosureTitle.weight))
                    .foregroundStyle(Palette.text)
                Text("Experimental. Reconnects to your DJI Mic while herdrup is in the background, so a press shows \u{201C}Tap to dictate\u{201D}. Uses more battery.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.herdrSwitch)
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
        .accessibilityIdentifier("voice-dji-mic-background-toggle")
    }

    private var djiMicStatusRow: some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.stackMedium) {
            StatusDot(djiMic.statusDot, pulsing: djiMic.statusPulsing)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(djiMic.statusLabel)
                    .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                    .foregroundStyle(Palette.text)
                if let name = djiMic.activeDeviceName {
                    Text(name)
                        .font(Typography.machine(DesignTokens.Text.CardSubtitle.size, DesignTokens.Text.CardSubtitle.weight))
                        .foregroundStyle(Palette.textDim)
                }
                if djiMic.effectiveConnectionState.isConnected, djiMic.lastButtonPressAt != nil {
                    Text("Button press received")
                        .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                        .foregroundStyle(Palette.textFaint)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("voice-dji-mic-status")
    }

    private var djiMicActionsRow: some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            if djiMic.effectiveConnectionState == .unauthorized {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                .foregroundStyle(Palette.brand)
                .buttonStyle(.plain)
                .accessibilityIdentifier("voice-dji-mic-open-settings")
            } else {
                Button(djiMic.isScanning ? "Stop scanning" : "Scan for DJI Mic") {
                    if djiMic.isScanning {
                        djiMic.stopScanning()
                    } else {
                        djiMic.startScanning()
                    }
                }
                .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                .foregroundStyle(djiMic.canScan ? Palette.brand : Palette.textFaint)
                .buttonStyle(.plain)
                .disabled(!djiMic.canScan)
                .accessibilityIdentifier("voice-dji-mic-scan")
            }

            if djiMic.savedDevice != nil {
                Button("Forget device") {
                    djiMic.forgetSavedDevice()
                }
                .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                .foregroundStyle(Palette.textDim)
                .buttonStyle(.plain)
                .accessibilityIdentifier("voice-dji-mic-forget")
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
    }

    private func djiMicDeviceRow(_ device: DJIMicDevice) -> some View {
        let isConnected = djiMic.connectedDevice?.id == device.id
        let isConnecting: Bool = {
            switch djiMic.effectiveConnectionState {
            case .connecting(let active), .reconnecting(let active):
                return active.id == device.id
            default:
                return false
            }
        }()

        return Button {
            djiMic.selectDevice(device)
        } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    Text(device.name)
                        .font(Typography.app(DesignTokens.Text.DisclosureTitle.size, DesignTokens.Text.DisclosureTitle.weight))
                        .foregroundStyle(Palette.text)
                    if let rssi = device.rssi {
                        Text("\(rssi) dBm")
                            .font(Typography.machine(DesignTokens.Text.CardSubtitle.size, DesignTokens.Text.CardSubtitle.weight))
                            .foregroundStyle(Palette.textFaint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isConnected {
                    Image(systemName: "checkmark")
                        .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                        .foregroundStyle(Palette.brand)
                        .frame(width: DesignTokens.Size.check, alignment: .trailing)
                        .accessibilityHidden(true)
                } else if isConnecting {
                    Text("Connecting…")
                        .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
                        .foregroundStyle(Palette.textDim)
                } else {
                    Text("Connect")
                        .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                        .foregroundStyle(Palette.brand)
                }
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("voice-dji-mic-device-\(device.id.uuidString)")
    }

    private var djiMicFooterText: String {
        guard djiMic.isEnabled else {
            return "Optional. Bluetooth stays off until enabled, and works with DJI Mic transmitters without pairing."
        }
        switch djiMic.effectiveConnectionState {
        case .unauthorized:
            return "To use a DJI Mic button, enable Bluetooth for herdrup in Settings."
        case .poweredOff:
            return "Turn on Bluetooth in iOS Settings or Control Center to connect your DJI Mic."
        case .bluetoothUnavailable:
            return "Bluetooth LE isn't available on this device."
        case .idle, .scanning, .connecting, .connected, .reconnecting:
            return "Optional. Bluetooth stays off when disabled, and works with DJI Mic transmitters without pairing."
        }
    }

    /// One agent: its name and aliases; tapping opens the aliases for removal and adding.
    private func aliasRow(_ agent: VoiceAgent) -> some View {
        let editing = aliasAgent == agent.name
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Button {
                aliasDraft = ""
                aliasAgent = editing ? nil : agent.name
            } label: {
                HStack(spacing: DesignTokens.Space.stackLarge) {
                    Text(agent.name)
                        .font(Typography.machine(DesignTokens.Text.DisclosureTitle.size))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(agent.aliases.isEmpty ? "Add alias" : agent.aliases.joined(separator: ", "))
                        .font(Typography.app(DesignTokens.Text.PillDetail.size))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: DesignTokens.Size.disclosureRow, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("voice-alias-agent-\(agent.name)")
            .accessibilityHint(editing ? "Closes aliases" : "Edits aliases")
            if editing {
                ForEach(agent.aliases, id: \.self) { alias in
                    Button {
                        commands.removeAlias(alias, for: agent.name)
                    } label: {
                        HStack(spacing: DesignTokens.Space.stackSmall) {
                            Text(alias)
                            Image(systemName: "xmark")
                                .accessibilityHidden(true)
                        }
                    }
                    .buttonStyle(.capsule(.secondary, .compact))
                    .accessibilityLabel("Remove alias \(alias)")
                    .accessibilityIdentifier("voice-alias-remove-\(alias)")
                }
                TextField("Another way you say \u{201C}\(agent.name)\u{201D}", text: $aliasDraft)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size))
                    .foregroundStyle(Palette.text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.done)
                    .onSubmit {
                        if commands.addAlias(aliasDraft, for: agent.name) { aliasDraft = "" }
                    }
                    .padding(.bottom, DesignTokens.Space.stackSmall)
                    .accessibilityIdentifier("voice-alias-field")
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, editing ? DesignTokens.Space.stackSmall : 0)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Typography.microLabel)
            .tracking(DesignTokens.Text.MicroLabel.tracking)
            .foregroundStyle(Palette.textFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Space.rowLead)
            .padding(.top, DesignTokens.Space.rowLead)
            .padding(.bottom, DesignTokens.Space.stackMedium)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Palette.hairlineQuiet)
            .frame(height: DesignTokens.Size.hairline)
            .padding(.leading, DesignTokens.Space.screenInset)
    }

    // MARK: - Actions

    private func beginShortcutRecording() {
        shortcutProblem = nil
        keyboard.isRecording = true
    }

    private func endShortcutRecording() {
        shortcutProblem = nil
        if keyboard.isRecording { keyboard.isRecording = false }
    }

    /// A combination pressed into the recorder: saved, or kept recording with the reason it was refused.
    private func recordShortcut(_ key: VoiceKeyboardShortcut.Key, _ modifiers: VoiceKeyboardShortcut.Modifiers) {
        switch VoiceKeyboardShortcut.make(key: key, modifiers: modifiers) {
        case .success(let shortcut):
            keyboard.set(shortcut)
            endShortcutRecording()
        case .failure(let problem):
            shortcutProblem = problem
        }
    }

    private func loadInitialState() {
        refreshKeyFromKeychain()
        let isPreset = VoiceOpenRouterPreset.preset(for: store.openRouterModel) != nil
        customModelMode = !isPreset
        customModelDraft = store.openRouterModel
    }

    private var isKeyDraftUntouched: Bool {
        if let snapshot = loadedKeySnapshot {
            return apiKeyDraft == snapshot
        }
        return !hasUserEditedWithoutSnapshot
    }

    private func refreshKeyFromKeychain() {
        if !testingKey && isKeyDraftUntouched {
            do {
                let latest = try store.loadAPIKey() ?? ""
                let changed = loadedKeySnapshot != nil && loadedKeySnapshot != latest
                loadedKeySnapshot = latest
                hasUserEditedWithoutSnapshot = false
                if apiKeyDraft != latest {
                    apiKeyDraft = latest
                }
                if changed {
                    keyStatus = nil
                }
            } catch {
                // Keep last known draft, edit state, and presence if Keychain is transiently unreadable.
            }
        } else {
            store.refreshFromKeychain()
        }
    }

    private func syncModelDraft(with updated: String) {
        let isPreset = VoiceOpenRouterPreset.preset(for: updated) != nil
        if isPreset {
            customModelMode = false
            customModelDraft = updated
        } else if !customModelMode {
            customModelMode = true
            customModelDraft = updated
        } else if VoiceOpenRouterPreset.resolvedModelID(customModelDraft) != updated {
            customModelDraft = updated
        }
    }

    private func cancelPendingVerification() {
        keyOpGeneration &+= 1
        verifyTask?.cancel()
        verifyTask = nil
        testingKey = false
    }

    /// Runs a single owned verification operation against OpenRouter BEFORE overwriting the saved
    /// Keychain key. Stale completions (superseded by another submit, Clear, or leaving the page)
    /// are ignored and can never write to Keychain.
    private func verifyAndSaveKey() {
        let candidate = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        cancelPendingVerification()
        let gen = keyOpGeneration
        testingKey = true
        keyStatus = nil
        verifyTask = Task {
            do {
                let info = try await OpenRouterVoiceClient().verifyKey(apiKey: candidate)
                guard !Task.isCancelled, keyOpGeneration == gen else { return }
                try store.saveAPIKey(candidate)
                let suffix = info.label.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                let currentDraft = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if currentDraft == candidate {
                    loadedKeySnapshot = apiKeyDraft
                    hasUserEditedWithoutSnapshot = false
                    keyStatus = .verified("Key verified & saved\(suffix)")
                } else {
                    loadedKeySnapshot = candidate
                    hasUserEditedWithoutSnapshot = false
                    keyStatus = .savedEarlier("Previous key saved\(suffix). Tap Save & test to verify this edited key.")
                }
            } catch let err as OpenRouterVoiceError {
                guard !Task.isCancelled, keyOpGeneration == gen else { return }
                if err != .cancelled {
                    let currentDraft = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    keyStatus = .failed(
                        currentDraft == candidate
                            ? err.userMessage
                            : "Previous key check failed: \(err.userMessage)"
                    )
                }
            } catch {
                guard !Task.isCancelled, keyOpGeneration == gen else { return }
                if !(error is CancellationError) {
                    let currentDraft = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let base = "Couldn't save key: \(error.localizedDescription)"
                    keyStatus = .failed(currentDraft == candidate ? base : "Previous key: \(base)")
                }
            }
            if keyOpGeneration == gen {
                verifyTask = nil
                testingKey = false
            }
        }
    }

    private func clearKey() {
        cancelPendingVerification()
        do {
            try store.deleteAPIKey()
            loadedKeySnapshot = ""
            hasUserEditedWithoutSnapshot = false
            apiKeyDraft = ""
            keyStatus = nil
        } catch {
            keyStatus = .failed("Couldn't clear key: \(error)")
        }
    }
}
