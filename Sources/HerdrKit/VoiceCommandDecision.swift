import Foundation

/// The session a voice capture belongs to: the owner home's machine (`host`, the key its
/// roster and aliases are stored under) and its session. A capture acts only in the scope it
/// started in; nil means no owner home is mounted.
public struct VoiceCommandScope: Hashable, Sendable {
    public let host: String
    public let session: String?

    public init(host: String, session: String?) {
        self.host = host
        self.session = session
    }
}

/// One dictation, from its start to the action taken on what it heard.
public struct VoiceCapture: Equatable, Sendable {
    public let id: UUID
    /// The scope current when the capture started.
    public let scope: VoiceCommandScope?

    public init(id: UUID = UUID(), scope: VoiceCommandScope?) {
        self.id = id
        self.scope = scope
    }
}

/// Where the transcript was dictated.
public enum VoiceCommandSurface: Equatable, Sendable {
    /// A composer: plain speech is its text.
    case composer
    /// The listening notice with no composer on screen: only commands act.
    case commandCapture
}

/// What a surface's speech may do.
public enum VoiceCommandPolicy: Equatable, Sendable {
    /// The owner's own panes: "open" and "tell" reach the owner's agents.
    case owner
    /// A guest pane: speech is only ever its own text; it never opens or messages the owner's
    /// agents, whatever it sounds like.
    case guest

    public var allowsAgentCommands: Bool { self == .owner }
}

/// A short line shown instead of acting.
public enum VoiceCommandNotice: Equatable, Sendable {
    case cancelled
    /// "open"/"tell" named no agent: nothing is sent anywhere.
    case noAgent(String)
    /// The connected machine or session changed while the capture ran or the picker was up.
    case scopeChanged
    /// Speech in a command capture that is not a command.
    case notACommand
    /// "press enter" ended a transcript that did not settle: the text stays, unsent.
    case unsettled
    /// The agent picked from the picker left the roster.
    case agentGone(String)

    public var text: String {
        switch self {
        case .cancelled: return "Cancelled"
        case .noAgent(let name): return "No agent named \u{201C}\(name)\u{201D}"
        case .scopeChanged: return "The session changed. Nothing was sent."
        case .notACommand: return "Didn't catch a command"
        case .unsettled: return "Dictation didn't finish. Nothing was sent."
        case .agentGone(let name): return "\(name) isn't connected anymore"
        }
    }
}

/// Several agents fit: the reader picks one. `choices` already carry whether a tell may send.
public struct VoiceCommandPicker: Equatable, Sendable {
    public let capture: VoiceCapture
    public let heard: String
    public let choices: [VoiceCommandChoice]

    public init(capture: VoiceCapture, heard: String, choices: [VoiceCommandChoice]) {
        self.capture = capture
        self.heard = heard
        self.choices = choices
    }
}

/// The one thing a finished capture does.
public enum VoiceCommandAction: Equatable, Sendable {
    /// Front the agent's page.
    case open(VoiceAgent)
    /// Front the agent's page with `message` in its composer, sending it only when `send`.
    case tell(VoiceAgent, message: String, send: Bool)
    /// Send `text` from the composer that dictated it. Only for a settled transcript.
    case submitToActive(String)
    /// Leave `text` in the composer that dictated it, unsent.
    case draft(String)
    /// "press enter" ended a transcript that never settled: put `text` (without the phrase) in
    /// the composer, unsent, and say so (``VoiceCommandNotice/unsettled``).
    case unsent(String)
    case picker(VoiceCommandPicker)
    case notice(VoiceCommandNotice)
}

/// Decides what a finished capture does. Every send needs a settled (final) transcript, the
/// scope the capture started in, and an agent that resolved without doubt; anything else
/// leaves the text unsent or shows a notice.
public enum VoiceCommandDecider {
    public static func decide(
        capture: VoiceCapture,
        transcript: String,
        transcriptIsFinal: Bool,
        matcher: AgentNameMatcher,
        currentScope: VoiceCommandScope?,
        surface: VoiceCommandSurface,
        policy: VoiceCommandPolicy
    ) -> VoiceCommandAction {
        guard policy.allowsAgentCommands else {
            return plain(transcript, transcriptIsFinal: transcriptIsFinal, surface: surface)
        }
        guard capture.scope == currentScope else { return .notice(.scopeChanged) }
        switch VoiceCommandResolver.resolve(transcript, matcher: matcher) {
        case .cancel:
            return .notice(.cancelled)
        case .dictation(let text):
            return surface == .composer ? .draft(text) : .notice(.notACommand)
        case .submit(let text):
            return submit(text, transcriptIsFinal: transcriptIsFinal, surface: surface)
        case .noAgent(let query):
            return .notice(.noAgent(query))
        case .open(let match):
            return .open(match.agent)
        case .tell(let match, let message, let submit):
            return .tell(match.agent, message: message, send: submit && transcriptIsFinal)
        case .ambiguous(let choices):
            let settled = choices.map { choice -> VoiceCommandChoice in
                guard case .tell(let message, let submit) = choice.intent else { return choice }
                return VoiceCommandChoice(match: choice.match,
                                          intent: .tell(message: message, submit: submit && transcriptIsFinal))
            }
            return .picker(VoiceCommandPicker(capture: capture, heard: choices.first?.match.query ?? "",
                                              choices: settled))
        }
    }

    /// The reader picked `choice` from `picker`. The scope must still be the capture's and the
    /// agent still in the roster.
    public static func choose(
        _ choice: VoiceCommandChoice,
        from picker: VoiceCommandPicker,
        matcher: AgentNameMatcher,
        currentScope: VoiceCommandScope?
    ) -> VoiceCommandAction {
        guard picker.capture.scope == currentScope else { return .notice(.scopeChanged) }
        let chosen = choice.match.agent
        guard let agent = matcher.agents.first(where: { $0.id == chosen.id }) else {
            return .notice(.agentGone(chosen.name))
        }
        switch choice.intent {
        case .open: return .open(agent)
        case .tell(let message, let submit): return .tell(agent, message: message, send: submit)
        }
    }

    /// A guest's speech: its own text, sent only for a settled "press enter"; "cancel" still cancels.
    private static func plain(
        _ transcript: String, transcriptIsFinal: Bool, surface: VoiceCommandSurface
    ) -> VoiceCommandAction {
        let interpretations = VoiceCommandParser.interpretations(transcript)
        if interpretations.first == .cancel { return .notice(.cancelled) }
        let (spoken, submits) = VoiceCommandParser.strippingSubmitPhrase(VoiceCommandParser.tokens(transcript))
        let text = VoiceCommandParser.text(spoken)
        guard submits else { return surface == .composer ? .draft(text) : .notice(.notACommand) }
        return submit(text, transcriptIsFinal: transcriptIsFinal, surface: surface)
    }

    private static func submit(
        _ text: String, transcriptIsFinal: Bool, surface: VoiceCommandSurface
    ) -> VoiceCommandAction {
        guard surface == .composer else { return .notice(.notACommand) }
        return transcriptIsFinal ? .submitToActive(text) : .unsent(text)
    }
}
