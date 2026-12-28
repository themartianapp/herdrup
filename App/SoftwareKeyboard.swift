import UIKit

/// The software keyboard as it is now. UIKit reports only its changes, so a terminal that
/// mounts while the keyboard is up (a refresh, a switch from Chat) would take it for down.
enum SoftwareKeyboard {
    /// The iPhone and iPad app on a Mac types with the Mac's own keyboard: no tap raises one.
    static let isAvailable = !ProcessInfo.processInfo.isiOSAppOnMac

    /// How much of the screen the keyboard covers.
    private(set) static var coveredHeight: CGFloat = 0

    /// Called once at launch, before a keyboard can rise.
    @MainActor static func startObserving() {
        for name in [UIResponder.keyboardWillChangeFrameNotification,
                     UIResponder.keyboardWillHideNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                if let covered = coverage(after: note, in: nil) { coveredHeight = covered }
            }
        }
    }

    /// How much of `window` the keyboard covers after `note`; of the whole screen without one.
    /// Called on the main thread, where UIKit posts its keyboard notifications.
    static func coverage(after note: Notification, in window: CGRect?) -> CGFloat? {
        MainActor.assumeIsolated { () -> CGFloat? in
            if note.name == UIResponder.keyboardWillHideNotification { return 0 }
            // The keyboard's screen (the notification's object since iOS 16.1), never
            // UIScreen.main: iPhone Duo has two displays.
            guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let screen = window ?? (note.object as? UIScreen)?.bounds else { return nil }
            return end.intersection(screen).height
        }
    }
}
