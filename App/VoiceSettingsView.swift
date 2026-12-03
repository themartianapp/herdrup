import HerdrKit
import SwiftUI

/// Settings › Voice: choose between free offline on-device dictation and BYOK OpenRouter audio
/// transcription, manage the Keychain-stored OpenRouter API key, pick a model, and edit the
/// personal vocabulary injected into both engines.
struct VoiceSettingsView: View {
    @ObservedObject var store: VoicePreferencesStore

    @State private var apiKeyDraft = ""
    @State private var keyLoaded = false
    @State private var showKey = false
    @State private var customModelMode = false
    @State private var customModelDraft = ""
    @State private var testingKey = false
    @State private var keyStatus: KeyStatus?

    private enum KeyStatus: Equatable {
        case saved
        case verified(String)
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
                }
                .settingsGroup()
                .padding(.horizontal, DesignTokens.Space.screenInset)

                Text("Your key is stored only in this device's Keychain. Audio is encoded in memory, transcribed and cleaned up in one request, and never saved.")
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 32)
                    .padding(.top, DesignTokens.Space.stackMedium)
            }

            sectionHeader("VOCABULARY")
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                Text("Personal dictionary")
                    .font(Typography.app(15, .semibold))
                    .foregroundStyle(Palette.text)
                TextField(
                    "herdr-app, gitmoot, TestFlight…",
                    text: $store.dictionary,
                    axis: .vertical
                )
                .font(Typography.machine(14))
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

            Text("Comma or newline separated. Active agent and topic names are added automatically for both engines.")
                .font(Typography.app(13))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 32)
                .padding(.top, DesignTokens.Space.stackMedium)
        }
        .padding(.bottom, 24)
        .onAppear { loadInitialState() }
        .onDisappear { persistDraftKeyIfNeeded() }
    }

    // MARK: - Sections

    private func engineRow(_ engine: VoiceEngine, title: String, subtitle: String) -> some View {
        Button {
            store.engine = engine
        } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    Text(title)
                        .font(Typography.app(17))
                        .foregroundStyle(Palette.text)
                    Text(subtitle)
                        .font(Typography.app(14))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: DesignTokens.Space.stackMedium)
                if store.engine == engine {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Palette.brand)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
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
                    .font(Typography.app(15, .semibold))
                    .foregroundStyle(Palette.text)
                Spacer()
                Button(showKey ? "Hide" : "Show") {
                    showKey.toggle()
                }
                .font(Typography.app(13, .semibold))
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
            .font(Typography.machine(14))
            .foregroundStyle(Palette.text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .textContentType(.password)
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .padding(.vertical, DesignTokens.Space.stackMedium)
            .background(Palette.ground, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous).stroke(Palette.hairline, lineWidth: 1))
            .onSubmit { saveAndTestKey() }
            .accessibilityIdentifier("voice-openrouter-key")

            HStack(spacing: DesignTokens.Space.stackLarge) {
                Button(testingKey ? "Checking…" : "Save & test") {
                    saveAndTestKey()
                }
                .font(Typography.app(14, .semibold))
                .foregroundStyle(Palette.brand)
                .buttonStyle(.plain)
                .disabled(testingKey || apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("voice-key-test")

                if store.hasAPIKey || !apiKeyDraft.isEmpty {
                    Button("Clear") {
                        clearKey()
                    }
                    .font(Typography.app(14, .semibold))
                    .foregroundStyle(Palette.textDim)
                    .buttonStyle(.plain)
                    .disabled(testingKey)
                    .accessibilityIdentifier("voice-key-clear")
                }

                Spacer()
            }

            if let keyStatus {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    switch keyStatus {
                    case .saved:
                        StatusDot(.done)
                        Text("Saved in Keychain")
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                    case .verified(let detail):
                        StatusDot(.done)
                        Text(detail)
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textDim)
                    case .failed(let message):
                        StatusDot(.died)
                        Text(message)
                            .font(Typography.app(13))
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
                    store.openRouterModel = picked
                    customModelDraft = picked
                }
            }
        )
        let choices: [(label: String, value: String)] =
            VoiceOpenRouterPreset.presets.map { (label: $0.name, value: $0.id) }
            + [(label: "Custom…", value: Self.customMenuSentinel)]
        let currentLabel = customModelMode
            ? "Custom"
            : (VoiceOpenRouterPreset.preset(for: store.openRouterModel)?.name ?? "Custom")
        let currentSubtitle = customModelMode
            ? "Any OpenRouter audio-input model ID."
            : (VoiceOpenRouterPreset.preset(for: store.openRouterModel)?.detail ?? store.openRouterModel)

        return HStack(spacing: DesignTokens.Space.stackLarge) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text("Model")
                    .font(Typography.app(17))
                    .foregroundStyle(Palette.text)
                Text(currentSubtitle)
                    .font(Typography.app(14))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DesignTokens.Space.stackMedium)
            StablePickerMenu(
                "Model",
                value: currentLabel,
                identifier: "voice-openrouter-model",
                selection: selectedBinding,
                choices: choices
            ) { pressed in
                HStack(spacing: 3) {
                    Text(currentLabel)
                        .font(Typography.app(17))
                        .foregroundStyle(Palette.textDim)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.textFaint)
                }
                .opacity(pressed ? 0.2 : 1)
            }
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
    }

    private var customModelRow: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            Text("Custom model ID")
                .font(Typography.app(14, .semibold))
                .foregroundStyle(Palette.textDim)
            TextField(VoiceOpenRouterPreset.defaultModelID, text: $customModelDraft)
                .font(Typography.machine(14))
                .foregroundStyle(Palette.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .onChange(of: customModelDraft) { _, updated in
                    let trimmed = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        store.openRouterModel = trimmed
                    }
                }
                .accessibilityIdentifier("voice-custom-model-field")
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(Typography.microLabel)
            .tracking(DesignTokens.Text.MicroLabel.tracking)
            .foregroundStyle(Palette.textFaint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 22)
            .padding(.bottom, DesignTokens.Space.stackMedium)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Palette.hairlineQuiet)
            .frame(height: 1)
            .padding(.leading, DesignTokens.Space.screenInset)
    }

    // MARK: - Actions

    private func loadInitialState() {
        if !keyLoaded {
            keyLoaded = true
            apiKeyDraft = (try? store.loadAPIKey()) ?? ""
        }
        let isPreset = VoiceOpenRouterPreset.preset(for: store.openRouterModel) != nil
        customModelMode = !isPreset
        customModelDraft = store.openRouterModel
    }

    private func persistDraftKeyIfNeeded() {
        guard keyLoaded else { return }
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let stored = (try? store.loadAPIKey()) ?? nil
        if stored != trimmed {
            try? store.saveAPIKey(trimmed)
        }
    }

    private func saveAndTestKey() {
        let trimmed = apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try store.saveAPIKey(trimmed)
        } catch {
            keyStatus = .failed("Couldn't save key: \(error)")
            return
        }
        testingKey = true
        keyStatus = .saved
        Task {
            do {
                let info = try await OpenRouterVoiceClient().verifyKey(apiKey: trimmed)
                let suffix = info.label.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                keyStatus = .verified("Key verified\(suffix)")
            } catch let err as OpenRouterVoiceError {
                keyStatus = .failed(err.userMessage)
            } catch {
                keyStatus = .failed("Couldn't verify key: \(error.localizedDescription)")
            }
            testingKey = false
        }
    }

    private func clearKey() {
        apiKeyDraft = ""
        keyStatus = nil
        do {
            try store.deleteAPIKey()
        } catch {
            keyStatus = .failed("Couldn't clear key: \(error)")
        }
    }
}
