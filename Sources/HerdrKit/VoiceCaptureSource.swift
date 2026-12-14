import Foundation

/// Where a request to start dictating came from.
public enum VoiceCaptureSource: Equatable, Hashable, Sendable {
    /// A DJI Mic press while HerdrUp is active.
    case djiMic
    /// A tap on the "Tap to dictate" notification a background DJI Mic press posted.
    case notification
    /// The "Dictate to herdrup" App Intent (Shortcuts, Action Button, Back Tap, Control Center).
    case intent
    /// The voice shortcut on a hardware keyboard (Settings › Voice, `VoiceKeyboardShortcut`).
    case keyboard

    /// The request launches or foregrounds the app, so it may wait for HerdrUp to become active
    /// and for the agent roster to load. A press in the app (DJI Mic or keyboard) never waits.
    public var launchGrace: TimeInterval {
        switch self {
        case .djiMic, .keyboard: return 0
        case .notification, .intent: return 20
        }
    }

    /// A capture the transmitter drove ends when its Bluetooth link drops; the next button press
    /// that would have stopped it can no longer arrive. The notification is DJI-driven too.
    public var endsOnHardwareLinkLoss: Bool {
        switch self {
        case .djiMic, .notification: return true
        case .intent, .keyboard: return false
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

/// What dictation is already running when a start request arrives.
public enum VoiceCaptureActivity: Equatable, Sendable {
    case none
    /// A command capture is listening: it can still be finished.
    case commandCaptureListening
    /// Dictation that a request must not touch: a command capture asking for permission or
    /// transcribing what it heard, or the app's own dictation engine otherwise busy.
    case busy

    /// What runs, read from the command capture's dictation engine rather than from its own
    /// bookkeeping: a capture record whose engine is not busy is left over from a session that
    /// ended without deciding, and it must not hold off every later request as "busy".
    public init(engine: SpeechDictationState, hasCapture: Bool) {
        switch engine {
        case .requesting, .recording:
            self = hasCapture ? .commandCaptureListening : .busy
        case .transcribing:
            self = .busy
        case .idle, .denied, .unavailable:
            self = .none
        }
    }
}

/// Decides when a start request is carried out, held, or dropped.
public enum VoiceCaptureRequestPolicy {
    public enum Decision: Equatable, Sendable {
        case start(VoiceCaptureRoute)
        /// Finish the listening command capture and resolve what it heard: invoking "Dictate to
        /// herdrup" again (tapping the notification, pressing the keyboard shortcut again) is how a
        /// capture started without the transmitter ends without it.
        case finishRunning
        /// Hold the request and decide again when something changes, or at `until`.
        case wait(until: Date)
        case drop(DropReason)
    }

    public enum DropReason: Equatable, Sendable {
        /// Dictation is already running: never start a second one over it.
        case busy
        /// HerdrUp did not become active in time; never listen in the background.
        case notActive
        /// A presentation (a sheet, a full-screen cover, an alert) hides the listening notice and
        /// stayed up past the grace: a command capture the reader cannot see or stop never starts.
        case obscured
        /// No composer and no agents to command: "Connect to a machine to use voice commands".
        case noAgents
    }

    public static func decide(
        source: VoiceCaptureSource,
        requestedAt: Date,
        now: Date,
        isAppActive: Bool,
        running: VoiceCaptureActivity,
        isObscured: Bool,
        hasActiveComposer: Bool,
        hasAgents: Bool
    ) -> Decision {
        switch running {
        case .none: break
        case .commandCaptureListening: return source == .djiMic ? .drop(.busy) : .finishRunning
        case .busy: return .drop(.busy)
        }
        let deadline = requestedAt.addingTimeInterval(source.launchGrace)
        let withinGrace = now < deadline
        guard isAppActive else { return withinGrace ? .wait(until: deadline) : .drop(.notActive) }
        // A composer that holds the hardware is on screen (a covered one gives it up), inside the
        // presentation if one is up: it dictates, as a direct transmitter press would.
        if hasActiveComposer { return .start(.composer) }
        guard !isObscured else { return withinGrace ? .wait(until: deadline) : .drop(.obscured) }
        if hasAgents { return .start(.commandCapture) }
        return withinGrace ? .wait(until: deadline) : .drop(.noAgents)
    }
}
