import Foundation

// Signing an omp agent in to an AI from its chat (jerryfane/herdr#1320): what herdr says about it,
// and every decision the card makes. The card draws a step from the fields herdr sends, never from
// the name of the service.

// MARK: - What herdr sends

/// Why an agent cannot answer yet (`setup_required`). Absent when it can.
public struct AgentSetupRequired: Decodable, Equatable, Hashable, Sendable {
    public let reason: String

    public init(reason: String) { self.reason = reason }

    /// Never throws: an odd value must not fail the agent list.
    public init(from decoder: Decoder) {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        reason = (try? container?.decode(String.self, forKey: .reason)) ?? ""
    }

    enum CodingKeys: String, CodingKey { case reason }

    public var needsSignIn: Bool { reason == "sign_in" }
}

/// A service omp can sign in to (`agent.signin.options`).
public struct AgentSignInProvider: Decodable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Sendable { case browser, code, key }

    public let id: String
    public let name: String
    /// Only for the line under the name. Nil: a kind this app does not know.
    public let kind: Kind?
    public let suggested: Bool

    public init(id: String, name: String, kind: Kind?, suggested: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.suggested = suggested
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        kind = Kind(rawValue: try c.decodeIfPresent(String.self, forKey: .kind) ?? "")
        suggested = try c.decodeIfPresent(Bool.self, forKey: .suggested) ?? false
    }

    enum CodingKeys: String, CodingKey { case id, name, kind, suggested }
}

public struct AgentSignInOptions: Decodable, Equatable, Sendable {
    public let providers: [AgentSignInProvider]
}

/// The running sign-in, as `start`, `submit`, `status` and `cancel` answer it.
public struct AgentSignIn: Decodable, Equatable, Sendable {
    public enum State: String, Sendable { case waiting, working, done, failed }

    public struct Input: Decodable, Equatable, Sendable {
        public enum Kind: String, Sendable { case code, key, text }

        /// Nil: a kind this app does not know, drawn as a plain field.
        public let kind: Kind?
        public let prompt: String?
        public let retry: Bool

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            kind = Kind(rawValue: try c.decodeIfPresent(String.self, forKey: .kind) ?? "")
            prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
            retry = try c.decodeIfPresent(Bool.self, forKey: .retry) ?? false
        }

        enum CodingKeys: String, CodingKey { case kind, prompt, retry }
    }

    /// Where the sign-in page returns to: an address on this phone.
    public struct Callback: Equatable, Sendable {
        public let port: UInt16
        public let path: String

        /// Nil for a port no app may open, or a path no request line can carry.
        public init?(port: Int, path: String) {
            guard (1024...65535).contains(port), path.hasPrefix("/"),
                  !path.contains(where: { $0.isWhitespace || $0 == "?" || $0 == "#" }) else { return nil }
            self.port = UInt16(port)
            self.path = path
        }
    }

    public let id: String
    public let provider: String
    public let state: State
    /// The page to open. Only ever https.
    public let url: URL?
    public let userCode: String?
    public let input: Input?
    public let callback: Callback?
    /// `error.code`. Its `detail` is for logs on the machine, so it is not read here.
    public let errorCode: String?

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = try c.decode(String.self, forKey: .provider)
        state = State(rawValue: try c.decode(String.self, forKey: .state)) ?? .working
        url = Self.page(try c.decodeIfPresent(String.self, forKey: .url))
        userCode = try c.decodeIfPresent(String.self, forKey: .userCode)
        input = try c.decodeIfPresent(Input.self, forKey: .input)
        callback = try c.decodeIfPresent(WireCallback.self, forKey: .callback)
            .flatMap { Callback(port: $0.port, path: $0.path) }
        errorCode = try c.decodeIfPresent(WireError.self, forKey: .error)?.code
    }

    public var isRunning: Bool { state == .waiting || state == .working }

    private static func page(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    private struct WireCallback: Decodable { let port: Int; let path: String }
    private struct WireError: Decodable { let code: String }

    enum CodingKeys: String, CodingKey {
        case id, provider, state, url, input, callback, error
        case userCode = "user_code"
    }
}

/// `signin` is absent when nothing runs.
struct AgentSignInReply: Decodable, Sendable { let signin: AgentSignIn? }

struct AgentSignInStartParams: Encodable, Sendable { let target: String; let provider: String }

struct AgentSignInSubmitParams: Encodable, Sendable {
    let target: String
    let signinID: String
    let value: String
    enum CodingKeys: String, CodingKey { case target, value, signinID = "signin_id" }
}

struct AgentSignInCancelParams: Encodable, Sendable {
    let target: String
    let signinID: String
    enum CodingKeys: String, CodingKey { case target, signinID = "signin_id" }
}

// MARK: - Which card

public enum AgentSetupCard: Equatable, Sendable {
    /// Which AI should answer?
    case signIn
    /// This is finished in the terminal.
    case terminal
}

extension AgentInfo {
    /// The card for an agent that cannot answer yet; nil when it can. An agent of another machine
    /// is refused by `agent.signin.*`, so it gets the terminal.
    public func setupCard(canSignIn: Bool) -> AgentSetupCard? {
        guard let setupRequired else { return nil }
        let isHere = machineID == nil && !paneID.contains("/")
        return setupRequired.needsSignIn && canSignIn && isHere ? .signIn : .terminal
    }
}

// MARK: - The choices

/// What the card offers, out of what omp has: a few tiles, the rest behind "A key".
public struct AgentSignInChoices: Equatable, Sendable {
    public enum Mark: Equatable, Sendable { case claude, chatGPT, google, other }

    public struct Tile: Equatable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let detail: String?
        public let mark: Mark
    }

    public let tiles: [Tile]
    /// Everything that is not a tile, OpenRouter first.
    public let others: [Tile]
    private let all: [AgentSignInProvider]

    private static let deviceID = "openai-codex-device"
    private static let browserID = "openai-codex"
    private static let openRouterID = "openrouter"

    public init(_ providers: [AgentSignInProvider]) {
        all = providers
        let hasDevice = providers.contains { $0.id == Self.deviceID }
        let first = providers.filter {
            $0.suggested && $0.id != Self.openRouterID && !($0.id == Self.browserID && hasDevice)
        }
        tiles = first.map(Self.tile)
        let rest = providers.filter { provider in !first.contains { $0.id == provider.id } }
        others = (rest.filter { $0.id == Self.openRouterID } + rest.filter { $0.id != Self.openRouterID })
            .map { provider in
                guard provider.id == Self.browserID, hasDevice else { return Self.tile(provider) }
                // Beside the ChatGPT tile this is the same plan by another way.
                return Tile(id: provider.id, title: "ChatGPT in the browser", detail: "Plus or Pro plan",
                            mark: .chatGPT)
            }
    }

    public var isEmpty: Bool { tiles.isEmpty && others.isEmpty }

    /// The line under "A key". It names OpenRouter only when omp offers it.
    public var othersDetail: String {
        others.first?.id == Self.openRouterID ? "OpenRouter and others" : "Other services"
    }

    /// The rest of the list, by any part of the name.
    public func others(matching search: String) -> [Tile] {
        let wanted = Self.folded(search.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !wanted.isEmpty else { return others }
        return others.filter { Self.folded($0.title).contains(wanted) || $0.id.contains(wanted) }
    }

    /// The service as the card names it.
    public func name(of provider: String) -> String {
        Self.known(provider, kind: nil)?.title ?? all.first { $0.id == provider }?.name ?? "this service"
    }

    /// Another way in to the same plan, for when `provider` failed.
    public func otherWay(for provider: String) -> String? {
        provider == Self.deviceID && all.contains { $0.id == Self.browserID } ? Self.browserID : nil
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
    }

    private static func tile(_ provider: AgentSignInProvider) -> Tile {
        known(provider.id, kind: provider.kind)
            ?? Tile(id: provider.id, title: provider.name, detail: detail(provider.kind, plan: nil), mark: .other)
    }

    /// Our own short names; everything else keeps omp's.
    private static func known(_ id: String, kind: AgentSignInProvider.Kind?) -> Tile? {
        switch id {
        case "anthropic":
            return Tile(id: id, title: "Claude", detail: detail(kind, plan: "Pro or Max plan"), mark: .claude)
        case deviceID, browserID:
            return Tile(id: id, title: "ChatGPT", detail: detail(kind, plan: "Plus or Pro plan"), mark: .chatGPT)
        case "google":
            return Tile(id: id, title: "Google", detail: detail(kind, plan: nil), mark: .google)
        default:
            return nil
        }
    }

    /// True for the way omp really uses: a plan is only named where an account signs in.
    private static func detail(_ kind: AgentSignInProvider.Kind?, plan: String?) -> String? {
        switch kind {
        case .key: return "With a key"
        case .browser, .code: return plan ?? "With your account"
        case nil: return nil
        }
    }
}

// MARK: - One step

/// What the card draws for a running sign-in, out of its fields alone.
public struct AgentSignInStep: Equatable, Sendable {
    public struct Field: Equatable, Sendable {
        /// The line above the field.
        public let label: String
        public let placeholder: String
        /// A key is never shown while it is typed.
        public let isSecret: Bool
        /// Only omp's own questions take an empty answer.
        public let allowsEmpty: Bool
    }

    public let title: String
    public let page: URL?
    public let pageTitle: String
    public let userCode: String?
    public let field: Field?
    /// The last answer was refused.
    public let wasRefused: Bool

    init(_ signIn: AgentSignIn, name: String, hidesField: Bool) {
        let input = signIn.state == .waiting && !hidesField ? signIn.input : nil
        let isKey = signIn.input?.kind == .key
        title = isKey ? "Add your \(name) key" : "Sign in to \(name)"
        page = signIn.url
        // The page asks for the code and covers this card, so the button takes it along.
        pageTitle = signIn.userCode != nil ? "Copy the code and open the page"
            : isKey ? "Get a \(name) key" : "Open the \(name) sign-in"
        userCode = signIn.userCode
        wasRefused = input?.retry ?? false
        field = input.map { input in
            switch input.kind {
            case .key:
                return Field(label: signIn.url == nil ? "Paste your key here" : "Copy your key there and paste it here",
                             placeholder: "Paste the key", isSecret: true, allowsEmpty: false)
            case .code where signIn.callback != nil:
                return Field(label: "If the last page will not load, copy its address and paste it here. "
                                + "If it shows a code, paste that.",
                             placeholder: "Paste the address", isSecret: false, allowsEmpty: false)
            case .code:
                return Field(label: "Then copy the code it shows and paste it here",
                             placeholder: "Paste the code", isSecret: false, allowsEmpty: false)
            case .text, nil:
                return Field(label: input.prompt ?? "Your answer", placeholder: "Your answer",
                             isSecret: false, allowsEmpty: input.kind == .text)
            }
        }
    }
}

// MARK: - What went wrong

/// Every failure in the words the card uses for it.
public enum AgentSignInProblem: Equatable, Sendable {
    case rejected, failed, cancelled, expired, ended
    /// omp cannot sign in from here: the terminal can.
    case unavailable
    /// The list of services did not come.
    case noList
    /// omp still asks for a sign-in long after it said it was done.
    case notTaken
    /// The sign-in goes on; only this answer, or this call, did not work.
    case badAnswer, unreachable

    public var text: String {
        switch self {
        case .rejected: "That sign-in was not accepted."
        case .failed: "The sign-in did not work."
        case .cancelled: "This sign-in was stopped. Maybe another device started one."
        case .expired: "This sign-in took too long and ran out."
        case .ended: "This sign-in has ended."
        case .unavailable: "Signing in does not work here right now. You can do it in the terminal."
        case .noList: "The list of services could not be loaded."
        case .notTaken: "You are signed in, but omp has not noticed yet."
        case .badAnswer: "That did not work. Please check it."
        case .unreachable: "Your machine does not answer right now."
        }
    }

    /// Why a sign-in ended, out of `error.code`.
    init(ending code: String?) {
        switch code {
        case "rejected": self = .rejected
        case "cancelled": self = .cancelled
        case "expired": self = .expired
        default: self = .failed
        }
    }

    /// Why a call was refused. Nil: nothing to tell, the next `status` says where things stand.
    init?(call error: Error) {
        switch (error as? APIError)?.code {
        case "signin_input_not_expected": return nil
        case "signin_not_found": self = .ended
        case "signin_unsupported", "signin_unavailable", "unknown_provider", "agent_not_running",
             "agent_not_found": self = .unavailable
        case "invalid_request": self = .badAnswer
        default: self = .unreachable
        }
    }
}

// MARK: - The sign-in from start to end

/// One sign-in of one agent. Each start, stop and choice opens a new `attempt`; an answer that
/// belongs to an older one changes nothing.
public struct AgentSignInFlow: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case choosing
        case starting(provider: String)
        case running(AgentSignIn)
        /// Signed in; the agent is about to take messages again.
        case signedIn(AgentSignIn)
        case failed(AgentSignInProblem, provider: String)
    }

    public private(set) var phase: Phase = .choosing
    public private(set) var attempt = 0
    /// Shown beside a step that goes on.
    public var note: AgentSignInProblem? { pollNote ?? answerNote }
    /// Why the last answer did not work: stays until the next answer or another step.
    private var answerNote: AgentSignInProblem?
    /// The machine cannot be asked: stays until it answers.
    private var pollNote: AgentSignInProblem?
    /// omp's question this app answers by itself, already answered once.
    private var answered: Set<String> = []
    /// Stopped by the user: a late `status` must not bring them back.
    private var dropped: Set<String> = []
    private var missedPolls = 0

    public init() {}

    /// The sign-in herdr still keeps open.
    public var running: AgentSignIn? {
        if case .running(let signIn) = phase { return signIn }
        return nil
    }

    public var provider: String? {
        switch phase {
        case .choosing: nil
        case .starting(let provider), .failed(_, let provider): provider
        case .running(let signIn), .signedIn(let signIn): signIn.provider
        }
    }

    public func step(named name: String) -> AgentSignInStep? {
        running.map { AgentSignInStep($0, name: name, hidesField: answersByItself($0)) }
    }

    /// Opens a new attempt; its answers carry the returned number.
    public mutating func start(_ provider: String) -> Int {
        open(.starting(provider: provider))
        return attempt
    }

    /// Back to the choices. Answers the sign-in to cancel on the machine, if one runs.
    public mutating func stop() -> AgentSignIn? {
        let old = running
        if let id = old?.id { dropped.insert(id) }
        open(.choosing)
        return old
    }

    /// An answer to `start`, `submit` or `status`. False: it came for an attempt that is over, so
    /// a sign-in it started must be cancelled.
    @discardableResult
    public mutating func received(_ signIn: AgentSignIn?, attempt: Int) -> Bool {
        guard attempt == self.attempt else { return false }
        missedPolls = 0
        guard let signIn else {
            // Nothing runs on the machine.
            switch phase {
            case .starting(let provider): phase = .failed(.ended, provider: provider)
            case .running(let gone): phase = .failed(.ended, provider: gone.provider)
            case .choosing, .signedIn, .failed: break
            }
            return true
        }
        if dropped.contains(signIn.id) { return true }
        switch signIn.state {
        case .waiting, .working:
            // An answer in flight when the sign-in finished must not reopen it.
            if case .signedIn(let done) = phase, done.id == signIn.id { return true }
            pollNote = nil
            if running != signIn {
                phase = .running(signIn)
                answerNote = nil
            }
        case .done:
            phase = .signedIn(signIn)
            clearNotes()
        case .failed:
            // An old failure says nothing to someone who has not chosen yet.
            guard phase != .choosing else { return true }
            phase = .failed(AgentSignInProblem(ending: signIn.errorCode), provider: signIn.provider)
            clearNotes()
        }
        return true
    }

    /// `start` did not come through.
    public mutating func startFailed(_ error: Error, attempt: Int) {
        guard attempt == self.attempt, case .starting(let provider) = phase else { return }
        phase = .failed(AgentSignInProblem(call: error) ?? .failed, provider: provider)
    }

    /// A new answer goes out: what was wrong with the last one no longer counts.
    public mutating func answering() { clearNotes() }

    /// `submit` was refused. The sign-in goes on unless herdr no longer has it.
    public mutating func submitFailed(_ error: Error, attempt: Int) {
        guard attempt == self.attempt, let running else { return }
        switch AgentSignInProblem(call: error) {
        case nil: answerNote = nil
        case .badAnswer?: answerNote = .badAnswer
        case .unreachable?: answerNote = .unreachable
        case let problem?: phase = .failed(problem, provider: running.provider)
        }
    }

    /// One `status` that fails is only a short gap; the second in a row is said.
    public mutating func statusFailed(_ error: Error, attempt: Int) {
        guard attempt == self.attempt, let running else { return }
        switch AgentSignInProblem(call: error) {
        case nil, .badAnswer?: break
        case .unreachable?:
            missedPolls += 1
            if missedPolls > 1 { pollNote = .unreachable }
        case let problem?: phase = .failed(problem, provider: running.provider)
        }
    }

    /// The agent still asks for a sign-in although herdr said "done" a while ago.
    public mutating func notTaken(attempt: Int) {
        guard attempt == self.attempt, case .signedIn(let signIn) = phase else { return }
        dropped.insert(signIn.id)
        phase = .failed(.notTaken, provider: signIn.provider)
    }

    /// The agent takes messages again. Answers the service, where this sign-in did it, and is
    /// ready for the next time.
    public mutating func finish() -> String? {
        var finished: String?
        if case .signedIn(let signIn) = phase {
            finished = signIn.provider
            dropped.insert(signIn.id)
        }
        open(.choosing)
        return finished
    }

    /// GitHub first asks for a company's address, which hardly anyone has: that question is
    /// answered with nothing, once. True when the caller should send that now.
    public mutating func takeEmptyAnswer() -> Bool {
        guard let running, answersByItself(running) else { return false }
        answered.insert(running.id)
        return true
    }

    private func answersByItself(_ signIn: AgentSignIn) -> Bool {
        guard signIn.provider == "github-copilot", signIn.state == .waiting, let input = signIn.input else { return false }
        return input.kind == .text && !input.retry && !answered.contains(signIn.id)
    }

    private mutating func open(_ next: Phase) {
        attempt += 1
        phase = next
        clearNotes()
        missedPolls = 0
    }

    private mutating func clearNotes() {
        answerNote = nil
        pollNote = nil
    }
}

// MARK: - The way back from the sign-in page

/// Decides about one request on the phone's own `127.0.0.1:<port>`: the sign-in page's return, or
/// something else that must not get through.
public struct AgentSignInReturn: Sendable {
    public enum Answer: Equatable, Sendable {
        /// The full address the page returned to, for `submit`.
        case accept(address: String)
        case refuse(status: Int)
    }

    /// A request head larger than this is refused.
    public static let maxHeadBytes = 16 * 1024

    private let callback: AgentSignIn.Callback
    /// What the opened page was given to hand back. Any page can ask for this address; only the
    /// sign-in's own knows it.
    private let state: String?

    /// `page`: the address that was opened.
    public init(_ callback: AgentSignIn.Callback, page: URL) {
        self.callback = callback
        state = Self.state(in: page.absoluteString)
    }

    private static func state(in address: String) -> String? {
        let value = URLComponents(string: address)?.queryItems?.first { $0.name == "state" }?.value
        return value?.isEmpty == false ? value : nil
    }

    /// `head`: everything before the empty line, without it.
    public func answer(to head: String) -> Answer {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2].hasPrefix("HTTP/1.") else { return .refuse(status: 400) }
        let hosts = lines.dropFirst().compactMap { line -> String? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "host" else { return nil }
            return parts[1].trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard hosts.count == 1, ["localhost:\(callback.port)", "127.0.0.1:\(callback.port)"].contains(hosts[0])
        else { return .refuse(status: 400) }
        let target = request[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard target[0] == callback.path else { return .refuse(status: 404) }
        guard request[0] == "GET" else { return .refuse(status: 405) }
        guard target.count == 2, !target[1].isEmpty else { return .refuse(status: 400) }
        let address = "http://localhost:\(callback.port)\(request[1])"
        if let state, Self.state(in: address) != state { return .refuse(status: 404) }
        return .accept(address: address)
    }

    /// The whole HTTP answer, page included.
    public static func response(to answer: Answer) -> Data {
        let (status, text): (String, String)
        switch answer {
        case .accept: (status, text) = ("200 OK", "You can close this page.")
        case .refuse(404): (status, text) = ("404 Not Found", "Nothing here.")
        case .refuse(405): (status, text) = ("405 Method Not Allowed", "Nothing here.")
        case .refuse: (status, text) = ("400 Bad Request", "Nothing here.")
        }
        let page = "<!doctype html><meta name=\"viewport\" content=\"width=device-width\">"
            + "<title>herdr</title><body style=\"font: 18px -apple-system; padding: 24px\">\(text)"
        return Data("""
            HTTP/1.1 \(status)\r
            Content-Type: text/html; charset=utf-8\r
            Content-Length: \(page.utf8.count)\r
            Cache-Control: no-store\r
            Connection: close\r
            \r
            \(page)
            """.utf8)
    }
}

// MARK: - Messages that wait

/// A message written while the agent could not answer. It is sent once, when it can.
public struct WaitingMessage: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    /// As it is shown.
    public let text: String
    /// As it is sent: with the addresses of attached files.
    public let prompt: String
    /// Written down before the prompt leaves. Found again after the app was closed, it means that
    /// nobody knows whether the message arrived, so only the user may send it again.
    public var isSending = false

    public init(id: String = UUID().uuidString, text: String, prompt: String) {
        self.id = id
        self.text = text
        self.prompt = prompt
    }
}

/// The waiting messages of one agent, kept on this device so that closing the app loses none.
/// Every step reads what is stored first: two chats of the same agent cannot both send one.
public struct WaitingMessages {
    private let defaults: UserDefaults
    private let key: String

    /// `machine` and `agent` together name one agent for good; a pane id alone would repeat.
    public init(machine: String, agent: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "waiting-messages.\(machine).\(agent)"
    }

    public var all: [WaitingMessage] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([WaitingMessage].self, from: $0) } ?? []
    }

    public func add(_ message: WaitingMessage) { store(all + [message]) }

    /// The next message to send by itself, marked before it leaves. A message whose fate is
    /// unknown holds the ones behind it: their order is part of what was said.
    public func claimNext() -> WaitingMessage? {
        guard let first = all.first, !first.isSending else { return nil }
        return claim(first.id)
    }

    /// A message the user sends by hand, whatever its mark says. Nil when it is gone.
    public func claim(_ id: String) -> WaitingMessage? {
        var messages = all
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return nil }
        messages[index].isSending = true
        store(messages)
        return messages[index]
    }

    /// The agent never got it: it waits again.
    public func release(_ id: String) {
        var messages = all
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].isSending = false
        store(messages)
    }

    /// Sent, or taken back.
    @discardableResult
    public func remove(_ id: String) -> WaitingMessage? {
        var messages = all
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return nil }
        let message = messages.remove(at: index)
        store(messages)
        return message
    }

    private func store(_ messages: [WaitingMessage]) {
        guard !messages.isEmpty else { return defaults.removeObject(forKey: key) }
        defaults.set(try? JSONEncoder().encode(messages), forKey: key)
    }
}
