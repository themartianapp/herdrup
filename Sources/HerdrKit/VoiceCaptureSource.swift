import Foundation

/// Where a request to start dictating came from.
public enum VoiceCaptureSource: Equatable, Hashable, Sendable {
    /// A DJI Mic press while HerdrUp is active.
    case djiMic
    /// A tap on the "Tap to dictate" notification a background DJI Mic press posted.
    case notification
    /// The "Dictate to herdrup" App Intent (Shortcuts, Action Button, Back Tap, Control Center).
    case intent

    /// The request launches or foregrounds the app, so it may wait for HerdrUp to become active
    /// and for the agent roster to load. A DJI Mic press in the app never waits.
    public var launchGrace: TimeInterval {
        switch self {
        case .djiMic: return 0
        case .notification, .intent: return 20
        }
    }

    /// A capture the transmitter drove ends when its Bluetooth link drops; the next button press
    /// that would have stopped it can no longer arrive. The notification is DJI-driven too.
    public var endsOnHardwareLinkLoss: Bool {
        switch self {
        case .djiMic, .notification: return true
        case .intent: return false
        }
    }
}

/// Where a start request lands once HerdrUp can listen.
public enum VoiceCaptureRoute: Equatable, Sendable {
    /// The composer on screen dictates, as if its DJI Mic button had been pressed: plain speech
    /// goes into the field and "press enter", "open …" and "tell …" still work.
    case composer
    /// No composer on screen: a command capture with the listening notice.
    case commandCapture
}

/// Decides when a start request is carried out, held, or dropped.
public enum VoiceCaptureRequestPolicy {
    public enum Decision: Equatable, Sendable {
        case start(VoiceCaptureRoute)
        /// Hold the request and decide again when something changes, or at `until`.
        case wait(until: Date)
        case drop(DropReason)
    }

    public enum DropReason: Equatable, Sendable {
        /// Dictation is already running: never start a second one over it.
        case busy
        /// HerdrUp did not become active in time; never listen in the background.
        case notActive
        /// No composer and no agents to command: "Connect to a machine to use voice commands".
        case noAgents
    }

    public static func decide(
        source: VoiceCaptureSource,
        requestedAt: Date,
        now: Date,
        isAppActive: Bool,
        isIdle: Bool,
        hasActiveComposer: Bool,
        hasAgents: Bool
    ) -> Decision {
        guard isIdle else { return .drop(.busy) }
        let deadline = requestedAt.addingTimeInterval(source.launchGrace)
        let withinGrace = now < deadline
        guard isAppActive else { return withinGrace ? .wait(until: deadline) : .drop(.notActive) }
        if hasActiveComposer { return .start(.composer) }
        if hasAgents { return .start(.commandCapture) }
        return withinGrace ? .wait(until: deadline) : .drop(.noAgents)
    }
}
