import AppIntents

/// "Dictate to herdrup": opens HerdrUp and starts dictating, from Shortcuts, Siri, the Action
/// Button, Back Tap, or the Control Center control (iOS 18). Running it again while its command
/// capture listens finishes that capture, like Done (`VoiceCaptureRequestPolicy`).
///
/// Compiled into the app AND the widget extension: a control's action must be an intent the
/// extension knows, and with `openAppWhenRun` the system opens the app and performs it there.
/// Only the app's copy acts; the extension never runs `perform()` itself.
struct DictateToHerdrUpIntent: AppIntent {
    static let title: LocalizedStringResource = "Dictate to herdrup"
    static let description = IntentDescription("Opens herdrup and starts dictating: speak to the open composer, or say \"open\" or \"tell\" and an agent's name. With no composer open, run it again to finish the command.")
    static let openAppWhenRun = true
    static let isDiscoverable = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !HERDR_WIDGET_EXTENSION
        VoiceCommandCenter.shared.startCapture(source: .intent)
        #endif
        return .result()
    }
}
