import HerdrKit
import SwiftUI
import UIKit

/// The voice shortcut chosen in Settings › Voice (`VoiceKeyboardShortcut`, ⇧⌘Space unless
/// changed), shared by the window's binding (`VoiceKeyboardBindings`), the UIKit views that answer
/// keys before it (the composer's `ReplyTextView`, the terminal), and the recorder.
///
/// Every binding does one thing: `VoiceCommandCenter.startCapture(source: .keyboard)`. Its
/// `VoiceCaptureRequestPolicy` turns a press while a command capture listens into Done, and a
/// composer on screen dictates as if its mic button had been pressed.
@MainActor
final class VoiceKeyboardShortcutStore: ObservableObject {
    static let shared = VoiceKeyboardShortcutStore()

    /// nil: turned off.
    @Published private(set) var shortcut: VoiceKeyboardShortcut?
    /// While the recorder waits for a combination no binding fires, so pressing the current one
    /// records it instead of starting a capture.
    @Published var isRecording = false

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        shortcut = VoiceKeyboardShortcut.load(from: defaults)
    }

    func set(_ shortcut: VoiceKeyboardShortcut?) {
        self.shortcut = shortcut
        VoiceKeyboardShortcut.save(shortcut, to: defaults)
    }

    /// The binding for a UIKit responder that answers keys itself, ahead of the text system's own
    /// handling (an ⌥ or ⌃ combination there would otherwise type or switch the input source).
    func keyCommand(action: Selector) -> UIKeyCommand? {
        guard let shortcut, !isRecording else { return nil }
        let command = UIKeyCommand(input: shortcut.key.keyCommandInput,
                                   modifierFlags: shortcut.modifiers.keyModifierFlags,
                                   action: action)
        command.wantsPriorityOverSystemBehavior = true
        return command
    }

    func toggleCapture() {
        VoiceCommandCenter.shared.startCapture(source: .keyboard)
    }

    #if DEBUG
    /// A mock launch starts at the default, as on a fresh install (UITestReset.launchResets).
    func resetForMockLaunch() {
        defaults.removeObject(forKey: VoiceKeyboardShortcutKeys.shortcut)
        isRecording = false
        shortcut = VoiceKeyboardShortcut.load(from: defaults)
    }
    #endif
}

extension VoiceKeyboardShortcut.Key {
    /// `UIKeyCommand.input` for this key.
    var keyCommandInput: String {
        switch self {
        case .space: return " "
        case .return: return "\r"
        case .tab: return "\t"
        case .delete: return "\u{8}"
        case .upArrow: return UIKeyCommand.inputUpArrow
        case .downArrow: return UIKeyCommand.inputDownArrow
        case .leftArrow: return UIKeyCommand.inputLeftArrow
        case .rightArrow: return UIKeyCommand.inputRightArrow
        case .character(let character): return String(character)
        }
    }

    var keyEquivalent: KeyEquivalent {
        switch self {
        case .space: return .space
        case .return: return .return
        case .tab: return .tab
        case .delete: return .delete
        case .upArrow: return .upArrow
        case .downArrow: return .downArrow
        case .leftArrow: return .leftArrow
        case .rightArrow: return .rightArrow
        case .character(let character): return KeyEquivalent(character)
        }
    }

    /// The key a hardware press names, or nil for a modifier on its own (and keys a shortcut
    /// cannot use).
    init?(_ key: UIKey) {
        switch key.keyCode {
        case .keyboardSpacebar: self = .space
        case .keyboardReturnOrEnter, .keypadEnter: self = .return
        case .keyboardTab: self = .tab
        case .keyboardDeleteOrBackspace: self = .delete
        case .keyboardUpArrow: self = .upArrow
        case .keyboardDownArrow: self = .downArrow
        case .keyboardLeftArrow: self = .leftArrow
        case .keyboardRightArrow: self = .rightArrow
        default:
            guard let key = Self.character(from: key.charactersIgnoringModifiers) else { return nil }
            self = key
        }
    }
}

extension VoiceKeyboardShortcut.Modifiers {
    init(_ flags: UIKeyModifierFlags) {
        self = []
        if flags.contains(.command) { insert(.command) }
        if flags.contains(.alternate) { insert(.option) }
        if flags.contains(.control) { insert(.control) }
        if flags.contains(.shift) { insert(.shift) }
    }

    var keyModifierFlags: UIKeyModifierFlags {
        var flags: UIKeyModifierFlags = []
        if contains(.command) { flags.insert(.command) }
        if contains(.option) { flags.insert(.alternate) }
        if contains(.control) { flags.insert(.control) }
        if contains(.shift) { flags.insert(.shift) }
        return flags
    }

    var eventModifiers: EventModifiers {
        var modifiers: EventModifiers = []
        if contains(.command) { modifiers.insert(.command) }
        if contains(.option) { modifiers.insert(.option) }
        if contains(.control) { modifiers.insert(.control) }
        if contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }
}

/// The window's voice keys: the shortcut on every screen, carried by a hidden zero-size button
/// like the split view's ⌘K (`keyboardShortcuts` in HerdrApp), and Esc while the island shows,
/// which cancels a capture or closes its notice or picker (`VoiceEscapeKeyCommand`).
struct VoiceKeyboardBindings: View {
    @ObservedObject private var store = VoiceKeyboardShortcutStore.shared
    @ObservedObject private var center = VoiceCommandCenter.shared

    var body: some View {
        ZStack {
            if let shortcut = store.shortcut, !store.isRecording {
                Button("Voice command") { store.toggleCapture() }
                    .keyboardShortcut(shortcut.key.keyEquivalent, modifiers: shortcut.modifiers.eventModifiers)
            }
            VoiceEscapeKeyCommand(active: center.isCapturing || center.feedback != nil)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Esc for the island as a UIKit key command that wants priority over system behavior, added to
/// the window's root view controller only while `active`, so Esc stays the terminal's and the
/// composer's otherwise. A SwiftUI `.keyboardShortcut(.escape)` button never received Esc here,
/// mounted with the island or kept mounted and disabled (macserve j_b12e1af1, j_f266c8f5).
private struct VoiceEscapeKeyCommand: UIViewRepresentable {
    let active: Bool

    func makeUIView(context: Context) -> HostView { HostView() }

    func updateUIView(_ view: HostView, context: Context) { view.setActive(active) }

    static func dismantleUIView(_ view: HostView, coordinator: ()) { view.setActive(false) }

    final class HostView: UIView {
        private let command: UIKeyCommand = {
            let command = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [],
                                       action: #selector(UIApplication.herdrCancelVoiceIsland(_:)))
            command.wantsPriorityOverSystemBehavior = true
            return command
        }()
        private var active = false
        /// The controller the command is on, nil while it is on none.
        private weak var owner: UIViewController?

        func setActive(_ active: Bool) {
            self.active = active
            sync()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            sync()
        }

        private func sync() {
            let target = active ? window?.rootViewController : nil
            guard target !== owner else { return }
            owner?.removeKeyCommand(command)
            target?.addKeyCommand(command)
            owner = target
        }
    }
}

extension UIApplication {
    /// The island's Esc (`VoiceEscapeKeyCommand`). The root view controller has no such action;
    /// UIKit finds it here, further up the same responder chain.
    @objc fileprivate func herdrCancelVoiceIsland(_ sender: UIKeyCommand) {
        let center = VoiceCommandCenter.shared
        if center.isCapturing { center.cancelCapture() } else { center.dismissNotice() }
    }
}

/// Settings › Voice's recorder: while mounted it holds the keyboard focus (no software keyboard:
/// it is no text input) and reports each hardware key press with its modifiers. A modifier
/// pressed on its own reports nothing; losing the focus ends recording.
struct VoiceShortcutRecorder: UIViewRepresentable {
    let onPress: (VoiceKeyboardShortcut.Key, VoiceKeyboardShortcut.Modifiers) -> Void
    let onEscape: () -> Void
    let onFocusLost: () -> Void

    func makeUIView(context: Context) -> KeyCaptureView {
        let view = KeyCaptureView()
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: KeyCaptureView, context: Context) {
        view.onPress = onPress
        view.onEscape = onEscape
        view.onFocusLost = onFocusLost
    }

    static func dismantleUIView(_ view: KeyCaptureView, coordinator: ()) {
        view.onFocusLost = nil
        if view.isFirstResponder { _ = view.resignFirstResponder() }
    }

    final class KeyCaptureView: UIView {
        var onPress: ((VoiceKeyboardShortcut.Key, VoiceKeyboardShortcut.Modifiers) -> Void)?
        var onEscape: (() -> Void)?
        var onFocusLost: (() -> Void)?

        override var canBecomeFirstResponder: Bool { true }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                self.becomeFirstResponder()
            }
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned { onFocusLost?() }
            return resigned
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let keys = presses.compactMap(\.key)
            guard !keys.isEmpty else { return super.pressesBegan(presses, with: event) }
            for key in keys {
                if key.keyCode == .keyboardEscape, key.modifierFlags.isDisjoint(with: [.command, .alternate, .control, .shift]) {
                    onEscape?()
                } else if let named = VoiceKeyboardShortcut.Key(key) {
                    onPress?(named, VoiceKeyboardShortcut.Modifiers(key.modifierFlags))
                }
            }
        }

        // The presses this view took never reach the responders behind it.
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.allSatisfy({ $0.key == nil }) { super.pressesEnded(presses, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.allSatisfy({ $0.key == nil }) { super.pressesCancelled(presses, with: event) }
        }
    }
}
