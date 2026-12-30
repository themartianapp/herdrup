import Foundation
import HerdrKit
import UserNotifications

/// The local "Tap to dictate to herdrup" notification a DJI Mic press posts while HerdrUp is in
/// the background (iOS never lets the app bring itself forward). Tapping it routes through
/// `PushTapTarget.voiceDictation` to `VoiceCommandCenter.startCapture(source: .notification)`.
enum DJIBackgroundDictation {
    /// Removals and posts share one identifier, so they run in the order they were asked for: a
    /// removal still waiting for the system must not take away a notification posted after it.
    private static let queue = DispatchQueue(label: "app.herdrup.dictation-notification", qos: .utility)

    /// Posts the notification only when notifications are already allowed; never prompts from the
    /// background (permission is asked when the user turns on background listening).
    static func post() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                break
            case .denied, .notDetermined:
                return
            @unknown default:
                return
            }
            let content = UNMutableNotificationContent()
            content.body = VoiceDictationNotification.body
            content.userInfo = VoiceDictationNotification.userInfo
            content.sound = .default
            // `.timeSensitive` would need the time-sensitive entitlement on the App ID and the
            // distribution profile; `.active` is the default level and needs nothing.
            content.interruptionLevel = .active
            // The fixed identifier replaces an older, still-delivered notification.
            let request = UNNotificationRequest(identifier: VoiceDictationNotification.identifier,
                                                content: content, trigger: nil)
            queue.async { center.add(request) }
        }
    }

    /// Requests notification permission when the user opts into background listening, so a
    /// background press has a way to reach them.
    static func requestAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    /// Clears the notification once HerdrUp is active: it is stale the moment the app is in front.
    /// Off the main thread: removing a pending request waits for the system's answer, and the
    /// whole app stood still for minutes while a freshly started system took its time.
    static func removeDelivered() {
        queue.async {
            let center = UNUserNotificationCenter.current()
            center.removeDeliveredNotifications(withIdentifiers: [VoiceDictationNotification.identifier])
            center.removePendingNotificationRequests(withIdentifiers: [VoiceDictationNotification.identifier])
        }
    }
}
