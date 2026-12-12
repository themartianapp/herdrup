import Foundation

/// The app's lifecycle state as the DJI Mic background policies see it (`UIApplication.State`).
public enum DJIMicAppActivity: Equatable, Sendable {
    case active
    case inactive
    case background
}

/// What a DJI Mic button edge does, given whether HerdrUp is in front.
///
/// iOS never lets an app bring itself to the foreground, so a press that arrives while HerdrUp is
/// in the background can only post a local notification the user taps ("Tap to dictate to herdrup").
/// While merely inactive (Control Center or Notification Center over it, a system alert) HerdrUp
/// is still on screen, so presses keep routing in the app: a running dictation must stay stoppable.
/// Only the rising edge (`.started`) posts: the falling edge of a second press must not post again,
/// and at most one notification goes out per ``minimumInterval``.
public enum DJIBackgroundPressPolicy {
    /// The shortest gap between two background notifications.
    public static let minimumInterval: TimeInterval = 5

    public enum Decision: Equatable, Sendable {
        /// HerdrUp is on screen: the press goes to the active composer or a command capture as usual.
        case routeInApp
        /// Post the "Tap to dictate" notification now.
        case postNotification
        /// Do nothing with this press.
        case skip(SkipReason)
    }

    public enum SkipReason: Equatable, Sendable {
        /// A falling edge in the background: the press that started it already posted.
        case fallingEdge
        /// A notification went out less than ``DJIBackgroundPressPolicy/minimumInterval`` ago.
        case rateLimited
    }

    public static func decide(
        edge: DJIMicButtonEdge,
        activity: DJIMicAppActivity,
        lastPostedAt: Date?,
        now: Date
    ) -> Decision {
        guard activity == .background else { return .routeInApp }
        guard edge == .started else { return .skip(.fallingEdge) }
        if let lastPostedAt, now.timeIntervalSince(lastPostedAt) < minimumInterval {
            return .skip(.rateLimited)
        }
        return .postNotification
    }
}

/// The local notification a background DJI Mic press posts, and how its tap is recognised.
public enum VoiceDictationNotification {
    /// One fixed identifier: a newer press replaces the older notification instead of stacking.
    public static let identifier = "herdr.voice.dictate"
    public static let userInfoKey = "herdr_voice"
    public static let userInfoValue = "dictate"
    public static let body = "Tap to dictate to herdrup"

    public static var userInfo: [String: String] { [userInfoKey: userInfoValue] }

    public static func matches(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo[userInfoKey] as? String == userInfoValue
    }
}

/// The DJI Mic link as the background policy sees it.
public enum DJIMicLinkStatus: Equatable, Sendable {
    /// Subscribed to the button characteristic: presses arrive.
    case connected
    /// A connect request is with the system; it completes whenever the mic is in range.
    case connecting
    /// The link dropped and the monitor's own backoff timer will retry. That timer cannot run
    /// while iOS keeps the app suspended.
    case waitingToRetry
    /// Not connected and nothing pending.
    case disconnected
}

/// What to do with the DJI Mic link while HerdrUp is not active.
///
/// - Keep listening **on**: a link that is not connected gets a system connect request
///   (`CBCentralManager.connect`, which has no timeout and survives suspension), so a mic switched
///   on or back in range while the phone sits in StandBy reconnects and its presses arrive.
///   Re-armed at most once per ``rearmInterval`` so a connect that fails at once cannot spin.
/// - Keep listening **off** (default): an existing connection is kept, so presses still arrive
///   while it holds, but a lost link is not chased in the background: retries pause until HerdrUp
///   is active again, where the foreground reconnect takes over.
public enum DJIMicBackgroundLinkPolicy {
    public static let rearmInterval: TimeInterval = 30

    public enum Action: Equatable, Sendable {
        case none
        /// Issue a system connect request for the saved mic.
        case armPendingConnect
        /// Cancel retries and pending connects until HerdrUp is active.
        case pauseUntilForeground
    }

    public static func action(
        activity: DJIMicAppActivity,
        keepListening: Bool,
        hasSavedDevice: Bool,
        link: DJIMicLinkStatus,
        lastArmedAt: Date?,
        now: Date
    ) -> Action {
        guard activity == .background, hasSavedDevice else { return .none }
        if keepListening {
            switch link {
            case .connected, .connecting:
                return .none
            case .waitingToRetry, .disconnected:
                if let lastArmedAt, now.timeIntervalSince(lastArmedAt) < rearmInterval { return .none }
                return .armPendingConnect
            }
        }
        switch link {
        case .connected, .disconnected:
            return .none
        case .connecting, .waitingToRetry:
            return .pauseUntilForeground
        }
    }
}
