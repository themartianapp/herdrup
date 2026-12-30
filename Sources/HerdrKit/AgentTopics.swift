import Foundation

// Wire types for an omp agent's topics (jerryfane/herdr#475, `capabilities.agent_topics`):
// `agent.topics.list/new/send/close/reopen/rename`, the `agent.topics.changed` event, and the
// `topic` param of `agent.transcript`. A topic is a permanent, titled worker conversation under
// the agent's own one (the Inbox); its chat is `agent.transcript` with `topic`.
//
// Decoding is forgiving below the list level, like the transcript's: a newer server may add
// states, send modes, change reasons or fields, and one unfamiliar value must not fail the list.

// MARK: - Topics

/// Where a topic's worker is (`AgentTopicState`).
public enum AgentTopicState: String, Sendable, Equatable, Decodable {
    case starting, running, idle, dead, closed
    /// A state this client does not know yet.
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentTopicState(rawValue: raw) ?? .unknown
    }

    /// The topic is taking a turn (or starting one).
    public var isWorking: Bool { self == .starting || self == .running }
}

/// One topic as `agent.topics.list` reports it, live from the agent (`AgentTopicInfo`).
public struct AgentTopic: Decodable, Sendable, Equatable, Identifiable {
    /// `topic_id`: the id every other topic call and `agent.transcript`'s `topic` take.
    public let id: String
    public let title: String
    public let state: AgentTopicState
    /// Turns the topic has run.
    public let turns: UInt64
    /// Messages waiting for the topic's current turn to end.
    public let queued: UInt64
    public let createdUnixMs: UInt64
    public let lastActivityUnixMs: UInt64
    /// The topic's newest step, in the agent's words.
    public let lastActivity: String?

    public init(id: String, title: String, state: AgentTopicState, turns: UInt64 = 0, queued: UInt64 = 0,
                createdUnixMs: UInt64 = 0, lastActivityUnixMs: UInt64 = 0, lastActivity: String? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.turns = turns
        self.queued = queued
        self.createdUnixMs = createdUnixMs
        self.lastActivityUnixMs = lastActivityUnixMs
        self.lastActivity = lastActivity
    }

    enum CodingKeys: String, CodingKey {
        case id = "topic_id"
        case title, state, turns, queued
        case createdUnixMs = "created_unix_ms"
        case lastActivityUnixMs = "last_activity_unix_ms"
        case lastActivity = "last_activity"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The id is what every call names the topic by: without it the row is useless.
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        state = try c.decodeIfPresent(AgentTopicState.self, forKey: .state) ?? .unknown
        turns = (try? c.decodeIfPresent(UInt64.self, forKey: .turns)) ?? 0
        queued = (try? c.decodeIfPresent(UInt64.self, forKey: .queued)) ?? 0
        createdUnixMs = (try? c.decodeIfPresent(UInt64.self, forKey: .createdUnixMs)) ?? 0
        lastActivityUnixMs = (try? c.decodeIfPresent(UInt64.self, forKey: .lastActivityUnixMs)) ?? 0
        lastActivity = (try? c.decodeIfPresent(String.self, forKey: .lastActivity)) ?? nil
    }

    /// When the topic last did something: its last activity, else when it was created.
    public var activityUnixMs: UInt64 { max(lastActivityUnixMs, createdUnixMs) }
}

/// One open topic suggestion, as `agent.topics.list` reports it (`AgentTopicSuggestionInfo`):
/// the agent proposes starting a topic with some of its Inbox messages, which it picked itself.
public struct AgentTopicSuggestion: Decodable, Sendable, Equatable, Identifiable {
    /// `suggestion_id`: what `agent.topics.accept_suggestion` / `dismiss_suggestion` take.
    public let id: String
    public let title: String
    /// Why the agent suggests it, in its words.
    public let reason: String
    /// The Inbox entries (`agent.transcript` ids) the topic would start with.
    public let messageIDs: [String]
    public let createdUnixMs: UInt64

    public init(id: String, title: String, reason: String = "", messageIDs: [String] = [], createdUnixMs: UInt64 = 0) {
        self.id = id
        self.title = title
        self.reason = reason
        self.messageIDs = messageIDs
        self.createdUnixMs = createdUnixMs
    }

    enum CodingKeys: String, CodingKey {
        case title, reason
        case id = "suggestion_id"
        case messageIDs = "message_ids"
        case createdUnixMs = "created_unix_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        reason = (try? c.decodeIfPresent(String.self, forKey: .reason)) ?? ""
        messageIDs = (try? c.decodeIfPresent([String].self, forKey: .messageIDs)) ?? []
        createdUnixMs = (try? c.decodeIfPresent(UInt64.self, forKey: .createdUnixMs)) ?? 0
    }

    /// How many earlier messages come along into the topic.
    public var messageCount: Int { messageIDs.count }
}

/// Result of `agent.topics.list` (`type: "agent_topics"`): the agent's topics, live from the
/// agent or from herdr's copy of its last list; empty when it has none (an unreachable agent
/// is an error instead).
public struct AgentTopicList: Decodable, Sendable, Equatable {
    public let agent: String
    public let paneID: String
    public let topics: [AgentTopic]
    /// The agent's open topic suggestions, oldest first. Nil when the agent's omp has no
    /// suggestions (the field is absent), empty when it has none open.
    public let suggestions: [AgentTopicSuggestion]?
    /// herdr answered from its copy of the list and could not refresh it from the agent (or
    /// has not yet: a copy read from the session file). False from a herdr without the copy.
    public let stale: Bool
    /// When herdr last had the list from the agent (`as_of_unix_ms`); nil from a herdr
    /// without the copy.
    public let asOfUnixMs: UInt64?

    public init(agent: String, paneID: String, topics: [AgentTopic], suggestions: [AgentTopicSuggestion]? = nil,
                stale: Bool = false, asOfUnixMs: UInt64? = nil) {
        self.agent = agent
        self.paneID = paneID
        self.topics = topics
        self.suggestions = suggestions
        self.stale = stale
        self.asOfUnixMs = asOfUnixMs
    }

    enum CodingKeys: String, CodingKey {
        case agent, topics, suggestions, stale
        case paneID = "pane_id"
        case asOfUnixMs = "as_of_unix_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? ""
        paneID = try c.decodeIfPresent(String.self, forKey: .paneID) ?? ""
        // One topic that does not decode is left out rather than failing the list.
        topics = try c.decode([Lossy<AgentTopic>].self, forKey: .topics).compactMap(\.value)
        let lossy = (try? c.decodeIfPresent([Lossy<AgentTopicSuggestion>].self, forKey: .suggestions)) ?? nil
        suggestions = lossy?.compactMap(\.value)
        stale = (try? c.decodeIfPresent(Bool.self, forKey: .stale)) ?? false
        asOfUnixMs = (try? c.decodeIfPresent(UInt64.self, forKey: .asOfUnixMs)) ?? nil
    }

    /// The topics `agent.list` read from the session file (`topic_sessions`), as rows to show
    /// before the agent's first list answers: titled, in no known state, newest first.
    public static func seeded(from sessions: [AgentTopicSession]) -> [AgentTopic] {
        let topics = sessions.filter { !$0.topicID.isEmpty }.map { session in
            AgentTopic(id: session.topicID, title: session.title ?? "", state: .unknown,
                       createdUnixMs: session.createdUnixMs ?? 0)
        }
        return AgentTopicList(agent: "", paneID: "", topics: topics).ordered
    }

    /// Topics in the order the Topics view lists them: open ones by last activity, newest
    /// first, then the closed ones the same way.
    public var ordered: [AgentTopic] {
        topics.sorted { a, b in
            let aClosed = a.state == .closed, bClosed = b.state == .closed
            if aClosed != bClosed { return !aClosed }
            if a.activityUnixMs != b.activityUnixMs { return a.activityUnixMs > b.activityUnixMs }
            return a.id < b.id
        }
    }
}

/// Decodes one element of an array, or nil when it does not decode.
private struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

// MARK: - Topic sessions (agent.list)

/// One topic transcript of an omp agent's current session, as `agent.list` / `agent.get`
/// report it from the session file on disk (`AgentTopicSession`), whether or not the agent can
/// be reached. Never throws: an element that is not what the schema says reads as an empty id,
/// which callers skip.
public struct AgentTopicSession: Decodable, Sendable, Equatable {
    public let topicID: String
    /// The topic's own session file.
    public let path: String
    /// The newest owner-facing title the session file records.
    public let title: String?
    public let createdUnixMs: UInt64?

    public init(topicID: String, path: String = "", title: String? = nil, createdUnixMs: UInt64? = nil) {
        self.topicID = topicID
        self.path = path
        self.title = title
        self.createdUnixMs = createdUnixMs
    }

    enum CodingKeys: String, CodingKey {
        case path, title
        case topicID = "topic_id"
        case createdUnixMs = "created_unix_ms"
    }

    public init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        topicID = (try? c?.decodeIfPresent(String.self, forKey: .topicID)) ?? ""
        path = (try? c?.decodeIfPresent(String.self, forKey: .path)) ?? ""
        title = (try? c?.decodeIfPresent(String.self, forKey: .title)) ?? nil
        createdUnixMs = (try? c?.decodeIfPresent(UInt64.self, forKey: .createdUnixMs)) ?? nil
    }
}

// MARK: - Results of the other calls

/// How `agent.topics.send` delivered a message (`AgentTopicSendMode`).
public enum AgentTopicSendMode: String, Sendable, Equatable, Decodable {
    /// Steered into the topic's running turn.
    case steered
    /// Queued behind the topic's running turn.
    case queued
    /// Started a new turn.
    case turn
    /// A delivery this client does not know yet.
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentTopicSendMode(rawValue: raw) ?? .unknown
    }
}

/// `agent.topics.new` (`agent_topic_created`), `agent.topics.send` (`agent_topic_sent`, with
/// `mode`) and close/reopen/rename (`agent_topic_updated`): the topic the call acted on.
struct AgentTopicResult: Decodable, Sendable {
    let topicID: String
    let mode: AgentTopicSendMode?

    enum CodingKeys: String, CodingKey {
        case topicID = "topic_id"
        case mode
    }
}

// MARK: - Params

struct AgentTopicsListParams: Encodable, Sendable {
    let target: String
}

struct AgentTopicsNewParams: Encodable, Sendable {
    let target: String
    let title: String
    let message: String
}

struct AgentTopicsSendParams: Encodable, Sendable {
    let target: String
    let topicID: String
    let message: String

    enum CodingKeys: String, CodingKey {
        case target, message
        case topicID = "topic_id"
    }
}

/// `agent.topics.close` / `agent.topics.reopen` (`AgentTopicTarget`).
struct AgentTopicTargetParams: Encodable, Sendable {
    let target: String
    let topicID: String

    enum CodingKeys: String, CodingKey {
        case target
        case topicID = "topic_id"
    }
}

struct AgentTopicsRenameParams: Encodable, Sendable {
    let target: String
    let topicID: String
    let title: String

    enum CodingKeys: String, CodingKey {
        case target, title
        case topicID = "topic_id"
    }
}

/// `agent.topics.accept_suggestion` / `agent.topics.dismiss_suggestion`
/// (`AgentTopicSuggestionTarget`). No `message_ids`: the agent picks the messages, the user
/// never does (owner decision 2026-11-22).
struct AgentTopicSuggestionParams: Encodable, Sendable {
    let target: String
    let suggestionID: String

    enum CodingKeys: String, CodingKey {
        case target
        case suggestionID = "suggestion_id"
    }
}

/// `agent.topics.set_enabled`: the owner's Topics switch for one omp agent. `when_idle`: if the
/// agent is working, herdr applies the switch when it next goes idle instead of cutting the turn.
struct AgentTopicsSetEnabledParams: Encodable, Sendable {
    let target: String
    let enabled: Bool
    let whenIdle: Bool

    enum CodingKeys: String, CodingKey {
        case target, enabled
        case whenIdle = "when_idle"
    }
}

/// `agent.get`: one agent as the server has it now.
struct AgentGetParams: Encodable, Sendable {
    let target: String
}

/// How "Cancel pending switch" ended (`HerdrClient.agentTopicsCancelPendingSwitch`).
public enum AgentTopicsPendingCancel: Sendable, Equatable {
    /// The agent still had a pending switch, so the cancel went out; herdr's answer.
    /// `changed: false, scheduled: false` is the cancel; anything else means the switch
    /// went through before the cancel reached herdr.
    case answered(AgentTopicsSwitched)
    /// Nothing was pending any more (herdr already applied or dropped it), so nothing was
    /// sent. `topicsEnabled` is the agent's state now.
    case notPending(topicsEnabled: Bool?)
}

// MARK: - Suggestion results

/// `agent.topics.accept_suggestion`: the topic started from the suggestion.
public struct AgentTopicSuggestionAccepted: Decodable, Sendable, Equatable {
    public let topicID: String
    /// The suggestion was accepted before (by anyone): `topicID` is that topic.
    public let alreadyAccepted: Bool

    public init(topicID: String, alreadyAccepted: Bool = false) {
        self.topicID = topicID
        self.alreadyAccepted = alreadyAccepted
    }

    enum CodingKeys: String, CodingKey {
        case topic
        case topicID = "topic_id"
        case alreadyAccepted = "already_accepted"
    }

    private struct TopicRef: Decodable {
        let topicID: String
        enum CodingKeys: String, CodingKey { case topicID = "topic_id" }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // herdr answers `topic_id`; `topic` (an id, or a topic with `topic_id`) is read too.
        if let id = try? c.decode(String.self, forKey: .topicID) {
            topicID = id
        } else if let id = try? c.decode(String.self, forKey: .topic) {
            topicID = id
        } else {
            topicID = try c.decode(TopicRef.self, forKey: .topic).topicID
        }
        alreadyAccepted = (try? c.decodeIfPresent(Bool.self, forKey: .alreadyAccepted)) ?? false
    }
}

/// `agent.topics.dismiss_suggestion`.
struct AgentTopicSuggestionDismissed: Decodable, Sendable {
    let alreadyDismissed: Bool

    enum CodingKeys: String, CodingKey { case alreadyDismissed = "already_dismissed" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alreadyDismissed = (try? c.decodeIfPresent(Bool.self, forKey: .alreadyDismissed)) ?? false
    }
}

/// `agent.topics.organise`: the review turn started at once, or `queued` behind the agent's
/// running turn. Its proposals arrive later as open suggestions.
struct AgentTopicsOrganiseStarted: Decodable, Sendable {
    let queued: Bool

    enum CodingKeys: String, CodingKey { case queued }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queued = (try? c.decodeIfPresent(Bool.self, forKey: .queued)) ?? false
    }
}

/// `agent.topics.set_enabled` (`type: "agent_topics_switched"`): whether the switch changed
/// anything (false: it already was so), the agent's topics state now, and whether it was
/// `scheduled` for when the agent goes idle (then `topicsEnabled` is still the old state).
public struct AgentTopicsSwitched: Decodable, Sendable, Equatable {
    public let agent: String
    public let changed: Bool
    public let topicsEnabled: Bool
    /// The agent was working and `when_idle` was set: the switch waits for the turn to end.
    /// False when absent (older server).
    public let scheduled: Bool

    public init(agent: String, changed: Bool, topicsEnabled: Bool, scheduled: Bool = false) {
        self.agent = agent
        self.changed = changed
        self.topicsEnabled = topicsEnabled
        self.scheduled = scheduled
    }

    enum CodingKeys: String, CodingKey {
        case agent, changed, scheduled
        case topicsEnabled = "topics_enabled"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = try c.decode(String.self, forKey: .agent)
        changed = try c.decode(Bool.self, forKey: .changed)
        topicsEnabled = try c.decode(Bool.self, forKey: .topicsEnabled)
        scheduled = try c.decodeIfPresent(Bool.self, forKey: .scheduled) ?? false
    }
}

// MARK: - Errors

/// Why an `agent.topics.*` call did not do what it asked. Anything else arrives as `.other`.
public enum AgentTopicsError: Error, Equatable, Sendable {
    /// The server does not advertise `agent_topics`: the call was never sent.
    case notAdvertised
    /// `topics_unsupported`: not a live omp agent.
    case unsupported
    /// `topics_unreachable`: the agent has not offered its topics, its control socket broke, or
    /// herdr did not find the agent in its pane for a moment. Passing.
    case unreachable
    /// `topics_timeout`: the agent did not answer in time.
    case timeout
    /// `topic_rejected`: the agent refused the command, with its reason.
    case rejected(String)
    /// `topic_not_found`.
    case topicNotFound
    /// `agent_not_found`.
    case agentNotFound
    /// The server does not advertise `agent_topic_suggestions`: the call was never sent.
    case suggestionsNotAdvertised
    /// `suggestion_not_found`.
    case suggestionNotFound
    /// `already_accepted`: a dismiss of a suggestion someone already started a topic from.
    case alreadyAccepted
    /// `organise_running`: an Organise turn is already running.
    case organiseRunning
    /// `seed_too_large`: the earlier messages are too big to copy into a new topic, even
    /// trimmed. No topic started and the suggestion stays open: Start may be tried again.
    case seedTooLarge
    /// `topics_disabled`: the agent runs without topics (its Topics switch is off).
    case topicsDisabled
    /// `invalid_message_ids`: the agent's picked messages are not in its conversation.
    case invalidMessageIDs
    case other(APIError)

    init(_ error: APIError) {
        switch error.code {
        case "topics_unsupported": self = .unsupported
        case "topics_unreachable": self = .unreachable
        case "topics_timeout": self = .timeout
        case "topic_rejected": self = .rejected(error.message)
        case "topic_not_found": self = .topicNotFound
        case "agent_not_found": self = .agentNotFound
        case "suggestion_not_found": self = .suggestionNotFound
        case "already_accepted": self = .alreadyAccepted
        case "organise_running": self = .organiseRunning
        case "seed_too_large": self = .seedTooLarge
        case "topics_disabled": self = .topicsDisabled
        case "invalid_message_ids": self = .invalidMessageIDs
        default:
            // An older server that cannot even deserialize the method.
            if error.code == "invalid_request",
               error.message.lowercased().contains("unknown variant"),
               error.message.contains("agent.topics") {
                self = .unsupported
            } else {
                self = .other(error)
            }
        }
    }
}

/// Why `agent.topics.set_enabled` did not switch. Anything else (agent.restart's own errors)
/// arrives as `.other`.
public enum AgentTopicsSwitchError: Error, Equatable, Sendable {
    /// The server does not advertise `agent_topics_switch`: the call was never sent.
    case notAdvertised
    /// `topics_build_missing`: the server has no omp build with topics configured.
    case buildMissing
    /// `not_omp`: only omp agents have topics.
    case notOmp
    /// `guest_forbidden`: the switch is the owner's.
    case guestForbidden
    /// `agent_directory_unavailable`: the agent's directory is not there to restart in.
    case directoryUnavailable
    case other(APIError)

    init(_ error: APIError) {
        switch error.code {
        case "topics_build_missing": self = .buildMissing
        case "not_omp": self = .notOmp
        case "guest_forbidden": self = .guestForbidden
        case "agent_directory_unavailable": self = .directoryUnavailable
        default: self = .other(error)
        }
    }
}

// MARK: - Discovery

/// When to ask an agent for its topics list again while it does not offer them (#758).
///
/// `topics_unreachable` is the steady answer of every omp agent without topics turned on,
/// so it backs off: 60 s, doubling, capped at 10 minutes. There are no short early retries:
/// an agent that is just starting changes its status (or its session) as it comes up, and
/// that resets the schedule (`reset()`), so the quick second look comes from the agent, not
/// from a timer. A timeout, a dropped connection and `agent_not_found` (the pane has no agent
/// for a moment while it restarts, herdrup#777) back off the same way. `topics_unsupported`
/// and a server without `agent_topics` stop discovery for good.
public struct TopicsDiscoveryBackoff: Sendable, Equatable {
    /// Seconds between attempts, the last one repeating.
    public static let delays: [UInt64] = [60, 120, 240, 480, 600]

    public enum Decision: Sendable, Equatable {
        /// The agent answered: it offers topics.
        case offered
        /// The agent will not offer topics: stop asking.
        case stop
        /// Ask again after this many seconds.
        case retry(afterSeconds: UInt64)
    }

    /// Retries scheduled since the start or the last `reset()`.
    public private(set) var attempt = 0

    /// The delays in use: `delays` unless a test or a mock passes its own.
    public let schedule: [UInt64]

    public init(schedule: [UInt64] = TopicsDiscoveryBackoff.delays) {
        self.schedule = schedule.isEmpty ? Self.delays : schedule
    }

    /// What to do after one `agent.topics.list` answer: nil error for a list.
    public mutating func decide(after error: Error?) -> Decision {
        guard let error else {
            attempt = 0
            return .offered
        }
        if let topics = error as? AgentTopicsError, topics.isPermanent { return .stop }
        let delays = schedule
        let seconds = delays[min(attempt, delays.count - 1)]
        attempt += 1
        return .retry(afterSeconds: seconds)
    }

    /// The agent changed (status, session, a topics change, a guest reconnect): start the
    /// schedule over.
    public mutating func reset() { attempt = 0 }
}

/// Runs discovery on `TopicsDiscoveryBackoff`'s schedule: one attempt, then the wait its
/// answer calls for, until the agent offers topics or refuses for good.
///
/// `wake()` (an `agent.topics.changed` for the agent) restarts the schedule and asks again
/// at once: it ends a wait in progress, and one that arrives while an attempt is still in
/// flight is kept and consumed before the next wait is installed, so it is never lost to a
/// full backoff sleep (herdrup#767). `attempt` returns nil when the agent answered with a list.
/// `sleep` is injectable so tests run the schedule without a clock.
@MainActor
public final class TopicsDiscoveryLoop {
    public typealias Attempt = @MainActor () async -> (any Error)?
    public typealias Sleep = @Sendable (_ seconds: UInt64) async -> Void

    private let schedule: [UInt64]
    private let attempt: Attempt
    private let sleep: Sleep
    /// A wake arrived since the current attempt started.
    private var woken = false
    private var wait: Task<Void, Never>?

    public init(schedule: [UInt64] = TopicsDiscoveryBackoff.delays,
                attempt: @escaping Attempt,
                sleep: @escaping Sleep = { seconds in try? await Task.sleep(nanoseconds: seconds * 1_000_000_000) }) {
        self.schedule = schedule
        self.attempt = attempt
        self.sleep = sleep
    }

    /// Until the agent offers topics or refuses for good, or the task is cancelled.
    public func run() async {
        var backoff = TopicsDiscoveryBackoff(schedule: schedule)
        while !Task.isCancelled {
            woken = false
            let error = await attempt()
            if Task.isCancelled { return }
            switch backoff.decide(after: error) {
            case .offered, .stop:
                return
            case .retry(let seconds):
                // A wake during the attempt: start over and ask again now, no wait.
                if woken {
                    backoff.reset()
                    continue
                }
                let sleep = self.sleep
                let pending = Task<Void, Never> { await sleep(seconds) }
                wait = pending
                await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
                wait = nil
                if woken { backoff.reset() }
            }
        }
    }

    /// The agent changed: ask again now, from the start of the schedule.
    public func wake() {
        woken = true
        wait?.cancel()
    }
}

/// How long Organise shows as running. `agent.topics.organise` only says the turn was
/// queued, and nothing reports its end. Organise is over when a proposal arrives that was
/// not open when it was asked, or after `timeout` (3 minutes). A turn that proposes nothing,
/// or only proposes again what is already open, therefore ends too (herdrup#797).
public struct TopicsOrganiseWait: Sendable, Equatable {
    public static let defaultTimeout: TimeInterval = 180

    public let timeout: TimeInterval
    /// When Organise was asked; nil when it is not running.
    public private(set) var startedAt: Date?
    /// The open suggestions when it was asked.
    private var known: Set<String> = []

    public init(timeout: TimeInterval = TopicsOrganiseWait.defaultTimeout) {
        self.timeout = timeout
    }

    public var isRunning: Bool { startedAt != nil }
    /// When it ends without a proposal.
    public var deadline: Date? { startedAt?.addingTimeInterval(timeout) }

    public mutating func start(at now: Date, open ids: [String]) {
        startedAt = now
        known = Set(ids)
    }

    public mutating func stop() {
        startedAt = nil
        known = []
    }

    /// Checks a list answer (its open suggestion ids), or the clock alone (`open` nil).
    /// True when Organise has just ended, and then it has stopped.
    public mutating func end(open ids: [String]?, now: Date) -> Bool {
        guard let deadline else { return false }
        let proposed = ids?.contains { !known.contains($0) } ?? false
        guard proposed || now >= deadline else { return false }
        stop()
        return true
    }
}

/// The suggestions this reader started or set aside. Each stays settled until the server lists
/// it open again: a topic that failed to start puts its suggestion back.
public struct SettledTopicSuggestions: Sendable, Equatable {
    /// When each was settled: after its call returned.
    private var settledAt: [String: Date] = [:]

    public init() {}

    public mutating func settle(_ id: String, at now: Date) { settledAt[id] = now }

    public func contains(_ id: String) -> Bool { settledAt[id] != nil }

    /// Takes one list answer, asked for at `requestedAt`, and returns the settled suggestions it
    /// puts back to open. A stale list is herdr's last one and may predate the Start or Not now,
    /// so what it still lists open says nothing (herdrup#970).
    public mutating func reopen(listedOpen ids: [String], stale: Bool, requestedAt: Date) -> [String] {
        guard !stale else { return [] }
        let reopened = ids.filter { id in settledAt[id].map { $0 < requestedAt } ?? false }
        for id in reopened { settledAt[id] = nil }
        return reopened
    }
}

/// The topics list's refresh rounds. Refreshes that arrive while a list call is in flight
/// coalesce into one more round. `waitUntilListed` is for a caller that needs something in the
/// list as it is now, such as a suggestion's Start opening the topic it just started
/// (herdrup#795, #806, #807).
@MainActor
public final class TopicsListRounds {
    /// One list call: true when the server answered (the local list is now that answer).
    public typealias Fetch = @MainActor () async -> Bool
    public typealias Sleep = @Sendable (_ seconds: UInt64) async -> Void

    private let sleep: Sleep
    private var running = false
    /// A refresh arrived during the round in flight: one more round, with its call.
    private var again: Fetch?
    /// Rounds started so far; a round's number is this count when it started.
    private var started = 0
    /// The newest round that answered.
    private var answered = 0
    /// `waitUntilListed` calls waiting for a round numbered above `after` to end.
    private var waiters: [(after: Int, resume: CheckedContinuation<Void, Never>)] = []

    public init(sleep: @escaping Sleep = { seconds in try? await Task.sleep(nanoseconds: seconds * 1_000_000_000) }) {
        self.sleep = sleep
    }

    /// Brings the list up to date. A call while a round is in flight asks for one more round
    /// and returns at once, without waiting for it. The rounds run in their own task: when the
    /// caller that started them is cancelled, the others still get theirs (herdrup#1591).
    public func refresh(_ fetch: @escaping Fetch) async {
        if running {
            again = fetch
            return
        }
        running = true
        // The subscriber may go away while a list call is blocked. Cancelling its
        // wait must not cancel the shared work or keep its event stream open.
        let (done, completion) = AsyncStream<Void>.makeStream()
        Task {
            await runRounds(fetch)
            completion.finish()
        }
        var wait = done.makeAsyncIterator()
        _ = await wait.next()
    }

    private func runRounds(_ fetch: @escaping Fetch) async {
        defer { running = false }
        var next: Fetch? = fetch
        while let current = next {
            started += 1
            let round = started
            if await current() { answered = max(answered, round) }
            let ended = waiters.filter { $0.after < round }
            waiters.removeAll { $0.after < round }
            for waiter in ended { waiter.resume.resume() }
            next = again
            // A second caller may already have queued this before the worker started.
            again = nil
        }
    }

    /// Waits until `isListed()` holds (by any round, even one already in flight when this was
    /// called) and answers true. Answers false once a round that started after the call has
    /// answered without it: the list is at least as new as the call and leaves it out (a start
    /// that failed). The call's mark is taken once (herdrup#807): a round the follow or the
    /// poll starts and answers during the backoff counts, and nothing is fetched again. A
    /// failed round keeps the old list and is retried after `retrySeconds`, up to `attempts`
    /// rounds in all; then the answer is `isListed()` (herdrup#806).
    public func waitUntilListed(attempts: Int = 3, retrySeconds: UInt64 = 1,
                                isListed: @MainActor () -> Bool,
                                _ fetch: @escaping Fetch) async -> Bool {
        let after = started
        /// Listed: true. A round from after the call answered without it: false.
        func decided() -> Bool? {
            if isListed() { return true }
            return answered > after ? false : nil
        }
        for attempt in 0..<max(attempts, 1) {
            if let answer = decided() { return answer }
            if attempt > 0 {
                await sleep(retrySeconds)
                if let answer = decided() { return answer }
            }
            if Task.isCancelled { return false }
            let mark = started
            if running {
                // The round in flight started before this attempt: ask for the next one and
                // wait until it ends.
                again = fetch
                await withCheckedContinuation { waiters.append((mark, $0)) }
            } else {
                await refresh(fetch)
            }
        }
        return isListed()
    }
}

/// The Topics view's list state across session-file seeding, live/cached `agent.topics.list`
/// snapshots (`stale`, `as_of_unix_ms`), and optimistic topic creation.
///
/// Kept in `HerdrKit` so `TopicsModel` and Linux unit tests exercise the exact decision rules:
/// - Responses whose `asOfUnixMs` is older than a previously accepted `asOfUnixMs` are ignored.
/// - Stale empty cached responses (`stale == true && topics.isEmpty`) keep seeded/existing rows
///   and do not flip `listAnswered` to true (so `"No topics yet."` is never shown while stale).
/// - Optimistically created topics insert a `.starting` placeholder immediately so a slow,
///   failed, or stale refresh cannot drop the reader back to the topics list.
public struct TopicsListState: Sendable, Equatable {
    /// Topics to display, in `AgentTopicList.ordered` order.
    public private(set) var topics: [AgentTopic] = []
    /// An authoritative (non-stale-empty) list has answered this page's life: the server's
    /// lists, not `topic_sessions`, decide the rows, and an empty list may show `"No topics yet."`.
    public private(set) var listAnswered = false
    /// The session file holds topics (`topic_sessions`).
    public private(set) var sessionTopicsKnown = false
    /// Newest accepted `as_of_unix_ms` (0 when none has been reported).
    public private(set) var lastAsOfUnixMs: UInt64 = 0
    /// Whether the latest accepted list was served from a stale cache.
    public private(set) var stale = false
    /// Topics created locally (`agent.topics.new`) that have not yet been superseded by a fresh
    /// (non-stale) list or observed in a server list.
    private var optimistic: [String: AgentTopic] = [:]

    public enum ApplyOutcome: Sendable, Equatable {
        /// `list.asOfUnixMs` was older than `lastAsOfUnixMs`: ignored completely.
        case ignoredOlder
        /// `list.stale && list.topics.isEmpty`: existing/seeded rows and `listAnswered` kept.
        case staleEmpty
        /// `list` updated `topics` (and marked `listAnswered = true`).
        case applied
    }

    public init() {}

    /// Whether the Topics list may show its `"No topics yet."` empty state.
    public func showsEmptyState(loaded: Bool, problem: String?) -> Bool {
        loaded && listAnswered && topics.isEmpty && problem == nil
    }

    /// Seeds the list from `agent.list`'s `topic_sessions` until an authoritative list answers.
    public mutating func seed(sessions: [AgentTopicSession]) {
        let rows = AgentTopicList.seeded(from: sessions)
        sessionTopicsKnown = !rows.isEmpty
        guard !listAnswered, !rows.isEmpty else { return }
        let merged = mergeOptimistic(into: rows)
        if merged != topics { topics = merged }
    }

    /// Optimistically inserts a newly created topic (`.starting`) if not already listed, so the
    /// chat opens at once and survives a slow, failed, or stale refresh.
    @discardableResult
    public mutating func insertOptimistic(id: String, title: String, nowUnixMs: UInt64) -> Bool {
        guard !id.isEmpty else { return false }
        guard !topics.contains(where: { $0.id == id }) else { return false }
        let placeholder = AgentTopic(
            id: id,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
            state: .starting,
            turns: 0,
            queued: 0,
            createdUnixMs: nowUnixMs,
            lastActivityUnixMs: nowUnixMs
        )
        optimistic[id] = placeholder
        topics = AgentTopicList(agent: "", paneID: "", topics: [placeholder] + topics).ordered
        return true
    }

    /// Applies one `agent.topics.list` response, honouring `asOfUnixMs` ordering and `stale`.
    @discardableResult
    public mutating func apply(_ list: AgentTopicList) -> ApplyOutcome {
        let asOf = list.asOfUnixMs ?? 0
        // An answer older than the list shown (a cache behind the refresh that brought it):
        // the newer list stays (matching herdrup-desktop desk_topics.go / web/desk.ts).
        if asOf > 0 && asOf < lastAsOfUnixMs {
            return .ignoredOlder
        }
        let ordered = list.ordered
        if list.stale && ordered.isEmpty {
            stale = true
            if asOf > 0 { lastAsOfUnixMs = asOf }
            return .staleEmpty
        }
        listAnswered = true
        stale = list.stale
        if asOf > 0 { lastAsOfUnixMs = asOf }
        if !list.stale {
            optimistic.removeAll()
            if ordered != topics { topics = ordered }
        } else {
            // Retire optimistic placeholders already present in the stale list; keep any still
            // absent so a stale cache cannot drop a topic created moments ago.
            for topic in ordered { optimistic.removeValue(forKey: topic.id) }
            let merged = mergeOptimistic(into: ordered)
            if merged != topics { topics = merged }
        }
        return .applied
    }

    /// Resets freshness tracking when the agent permanently stops offering topics.
    public mutating func resetFreshness() {
        lastAsOfUnixMs = 0
        stale = false
        optimistic.removeAll()
    }

    private func mergeOptimistic(into base: [AgentTopic]) -> [AgentTopic] {
        guard !optimistic.isEmpty else { return base }
        let ids = Set(base.map(\.id))
        let missing = optimistic.values.filter { !ids.contains($0.id) }
        guard !missing.isEmpty else { return base }
        return AgentTopicList(agent: "", paneID: "", topics: missing + base).ordered
    }
}

extension AgentTopicsError {
    /// The agent will not offer topics for the rest of this page's life: `topics_unsupported`
    /// or a server without `agent_topics`. Anything else may pass, `agent_not_found` too: a
    /// restarting agent leaves its pane without one for a moment (herdrup#777).
    public var isPermanent: Bool {
        switch self {
        case .unsupported, .notAdvertised: return true
        case .unreachable, .timeout, .rejected, .topicNotFound, .agentNotFound, .suggestionsNotAdvertised,
             .suggestionNotFound, .alreadyAccepted, .organiseRunning, .seedTooLarge, .topicsDisabled, .invalidMessageIDs,
             .other: return false
        }
    }
}

// MARK: - Event

/// Why a topic changed (`AgentTopicChangeReason`).
public enum AgentTopicChangeReason: String, Sendable, Equatable, Decodable {
    case spawned
    case turnStarted = "turn_started"
    case turnSettled = "turn_settled"
    case closed, reopened, retitled
    /// A topic suggestion opened, was accepted or dismissed: `suggestionID` names it and
    /// `topicID` is empty.
    case suggested
    case suggestionAccepted = "suggestion_accepted"
    case suggestionDismissed = "suggestion_dismissed"
    /// The agent restored the topic with its session (startup, session switch).
    case restored
    /// A Start that answered accepted, but the topic ended before its first turn: `topicID`
    /// names it, `suggestionID` the suggestion (open again), `code` why when the agent says.
    case startFailed = "start_failed"
    /// herdr refreshed its copy of the agent's list in the background and it changed;
    /// `topicID` is empty.
    case listed
    /// A reason this client does not know yet.
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AgentTopicChangeReason(rawValue: raw) ?? .unknown
    }
}

/// One of an omp agent's topics changed (`agent.topics.changed`, event data
/// `agent_topics_changed`).
public struct AgentTopicsChange: Decodable, Sendable, Equatable {
    public let paneID: String
    public let workspaceID: String?
    public let agent: String?
    /// Empty for the suggestion reasons.
    public let topicID: String
    public let reason: AgentTopicChangeReason
    /// The suggestion a `suggested` / `suggestion_accepted` / `suggestion_dismissed` /
    /// `start_failed` names.
    public let suggestionID: String?
    /// Why a `start_failed` topic ended, when the agent says (a machine code).
    public let code: String?

    public init(paneID: String, workspaceID: String? = nil, agent: String? = nil, topicID: String,
                reason: AgentTopicChangeReason, suggestionID: String? = nil, code: String? = nil) {
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.agent = agent
        self.topicID = topicID
        self.reason = reason
        self.suggestionID = suggestionID
        self.code = code
    }

    enum CodingKeys: String, CodingKey {
        case agent, reason, code
        case paneID = "pane_id"
        case workspaceID = "workspace_id"
        case topicID = "topic_id"
        case suggestionID = "suggestion_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        paneID = try c.decode(String.self, forKey: .paneID)
        topicID = (try? c.decodeIfPresent(String.self, forKey: .topicID)) ?? ""
        workspaceID = try? c.decodeIfPresent(String.self, forKey: .workspaceID)
        agent = try? c.decodeIfPresent(String.self, forKey: .agent)
        reason = (try? c.decodeIfPresent(AgentTopicChangeReason.self, forKey: .reason)) ?? .unknown
        suggestionID = (try? c.decodeIfPresent(String.self, forKey: .suggestionID)) ?? nil
        code = (try? c.decodeIfPresent(String.self, forKey: .code)) ?? nil
    }
}

/// One line of `HerdrClient.subscribeTopicChanges()`.
public enum AgentTopicsStreamLine: Sendable, Equatable {
    /// The acknowledgement.
    case started
    case changed(AgentTopicsChange)
    /// Anything else: a heartbeat, another kind, or a payload this client cannot read.
    case other

    /// Decodes one stream line. Throws the server's `APIError` for an error line (a server
    /// that refuses the subscription); every other shape is `.other`, so a newer server
    /// cannot end the stream.
    public static func decode(_ line: String) throws -> AgentTopicsStreamLine {
        let data = Data(line.utf8)
        let decoder = JSONDecoder()
        if let failure = try? decoder.decode(ErrorEnvelope.self, from: data) { throw failure.error }
        guard let probe = try? decoder.decode(Probe.self, from: data) else { return .other }
        if probe.result?.type == "subscription_started" { return .started }
        guard let event = probe.event?.replacingOccurrences(of: ".", with: "_"),
              event == "agent_topics_changed",
              let change = try? decoder.decode(Payload.self, from: data).data
        else { return .other }
        return .changed(change)
    }

    /// Each key read on its own: an `event` that is not a string (another line shape) must
    /// not hide a `result`.
    private struct Probe: Decodable {
        struct Result: Decodable { let type: String? }
        let event: String?
        let result: Result?

        enum CodingKeys: String, CodingKey { case event, result }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            event = (try? c.decodeIfPresent(String.self, forKey: .event)) ?? nil
            result = (try? c.decodeIfPresent(Result.self, forKey: .result)) ?? nil
        }
    }

    private struct Payload: Decodable {
        let data: AgentTopicsChange
    }
}
