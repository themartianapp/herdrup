import SwiftUI
import UIKit
import WebKit

// Escape in the side panel. UIKit looks for a plain key's command from the focused view up, so a
// SwiftUI escape shortcut gets nothing while no view has the keyboard focus, and a focused web page
// takes the key for itself. `PanelEscapeKey` covers the first case, `PanelWebView` the second.

private struct PanelEscapeActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor () -> Void)? = nil
}

extension EnvironmentValues {
    /// What Escape does in the side panel around this view; nil when it has nothing to do.
    var panelEscape: (@MainActor () -> Void)? {
        get { self[PanelEscapeActionKey.self] }
        set { self[PanelEscapeActionKey.self] = newValue }
    }
}

private extension UIView {
    /// The Escape command of this view, unless something is presented over its screen: Escape is
    /// for that then.
    func escapeCommands(_ action: Selector) -> [UIKeyCommand] {
        let controller = sequence(first: self as UIResponder, next: \.next)
            .first { $0 is UIViewController } as? UIViewController
        guard controller?.presentedViewController == nil else { return [] }
        let command = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: action)
        command.wantsPriorityOverSystemBehavior = true
        return [command]
    }

    var focusedView: UIView? {
        if isFirstResponder { return self }
        for view in subviews {
            if let focused = view.focusedView { return focused }
        }
        return nil
    }
}

/// Holds the keyboard focus while Escape has something to do in the panel and no other view has the
/// focus. It is no text input, so no software keyboard comes up, and it never takes the focus from a
/// field, a page or a terminal.
struct PanelEscapeKey: UIViewRepresentable {
    /// A closed or changed tab can take the focused view with it.
    let activeTab: String?
    let action: (@MainActor () -> Void)?

    func makeUIView(context: Context) -> KeyView {
        let view = KeyView()
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: KeyView, context: Context) {
        let changed = (view.onEscape == nil) != (action == nil) || view.activeTab != activeTab
        view.onEscape = action
        view.activeTab = activeTab
        if changed { view.syncFocus() }
    }

    static func dismantleUIView(_ view: KeyView, coordinator: ()) {
        view.onEscape = nil
        if view.isFirstResponder { _ = view.resignFirstResponder() }
    }

    final class KeyView: UIView {
        var onEscape: (@MainActor () -> Void)?
        var activeTab: String?

        override init(frame: CGRect) {
            super.init(frame: frame)
            // The composer can let go of the focus after the panel is already full size.
            for name in [UITextField.textDidEndEditingNotification, UITextView.textDidEndEditingNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(syncFocus), name: name, object: nil)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override var canBecomeFirstResponder: Bool { onEscape != nil }

        override var keyCommands: [UIKeyCommand]? {
            onEscape == nil ? nil : escapeCommands(#selector(escapePressed))
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { syncFocus() }
        }

        /// On the next turn of the main queue, when the view that loses the focus has let go of it
        /// and SwiftUI has finished its update.
        @objc func syncFocus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                guard self.onEscape != nil else {
                    if self.isFirstResponder { _ = self.resignFirstResponder() }
                    return
                }
                if let focused = window.focusedView, !self.isDescendant(of: focused) { return }
                if !self.isFirstResponder { _ = self.becomeFirstResponder() }
            }
        }

        @objc private func escapePressed() { onEscape?() }
    }
}

/// A web view that leaves Escape to the side panel around it, also while its page has the focus.
final class PanelWebView: WKWebView {
    var onEscape: (@MainActor () -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        guard onEscape != nil else { return super.keyCommands }
        return (super.keyCommands ?? []) + escapeCommands(#selector(escapePressed))
    }

    @objc private func escapePressed() { onEscape?() }
}
