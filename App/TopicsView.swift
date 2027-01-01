import HerdrKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// An omp agent's Topics (option D, jerryfane/herdr#475): the agent is a front desk (the Inbox,
// its own conversation) and every topic a permanent worker conversation under it. Inside the
// agent's page a `Topics | Chat | Terminal` switch; Topics lists the Inbox pinned first, then
// the topics by last activity. On a phone a topic opens its chat full width; on iPad (regular
// width) the topics column stays beside the open topic's chat, next to the app's agent rail.
//
// Owner and guest share all of it (owner decision 2026-11-19): only the server's
// `agent_topics` capability gates it. The owner follows `agent.topics.changed`; a guest has no
// event stream and polls `agent.topics.list` every 15 s while the view is on screen.

/// The page's Topics state, owned by the page so a switch to Chat or the Terminal and back
/// keeps the list, the open topic and each topic's loaded conversation.
@MainActor
final class TopicsModel: ObservableObject {
    @Published private(set) var topics: [AgentTopic] = []
    /// The agent's open topic suggestions, oldest first: Organise's proposals and the ones it
    /// made in the Inbox. Listed ticked above the topics.
    @Published private(set) var suggestions: [AgentTopicSuggestion] = []
    /// The agent's omp serves suggestions (`suggestions` on its list) on a server with
    /// `agent_topic_suggestions`: the list offers Organise.
    @Published private(set) var suggestionsServed = false
    /// Proposals the reader unticked; every other one is ticked.
    @Published private var unticked: Set<String> = []
    /// Organise was asked and its proposals have not arrived yet.
    @Published private(set) var organising = false
    /// What Organise is doing, or why it did not start.
    @Published private(set) var organiseNote: String?
    /// Create N topics or Not now is going through the proposals.
    @Published private(set) var settling = false
    /// Organise's end: a new proposal, or 3 minutes after it was asked, since nothing reports
    /// a turn that proposed nothing (herdrup#797).
    private var organiseWait = TopicsOrganiseWait(timeout: TopicsModel.organiseTimeout)
    /// Ends Organise at its deadline when no list comes.
    private var organiseExpiry: Task<Void, Never>?
    /// The agent's name, from its list (the proposals' heading).
    @Published private(set) var agentName = ""
    /// The first list call answered, either way.
    @Published private(set) var loaded = false
    /// The agent answered `agent.topics.list` this session: the page offers Topics.
    @Published private(set) var offered = false
    /// The server pages a topic's conversation (`agent_transcript_topic`); nil until known.
    /// False is for good: no topic chat can be shown on this server (herdrup#766, #775).
    @Published private(set) var topicTranscripts: Bool?
    /// The agent will not offer topics for this page's life (`topics_unsupported`, no
    /// `agent_topics`): discovery stopped for good. Not `agent_not_found`: a restarting agent
    /// leaves its pane without one for a moment, and its topics come back (herdrup#777). Not
    /// `topics_unsupported` while the session file holds topics either (`seed(sessions:)`).
    private(set) var refused = false
    /// Why the newest list call failed. The last list stays on screen (`topics_unreachable`
    /// keeps it, as herdr's API asks); the list shows this only while it has no topic
    /// (`listedProblem`).
    @Published private(set) var problem: String?
    /// The problem line the list shows: only while no topic is listed. Over rows that are
    /// there it said "The agent didn't answer in time." while the list itself was fine
    /// (owner, 2026-11-25), so the rows stay and say nothing.
    var listedProblem: String? { topics.isEmpty ? problem : nil }
    /// An authoritative (non-stale-empty) list has answered this page's life: published so
    /// the empty state ("No topics yet.") appears as soon as a fresh empty list settles.
    @Published private(set) var listAnswered = false
    /// Pure list state shared with HerdrKit tests: seeding, `stale`/`asOfUnixMs` freshness,
    /// and optimistic creation.
    private var listState = TopicsListState()
    /// Whether the list may show `"No topics yet."`: only after an authoritative empty list
    /// with no error to show instead.
    var showsEmptyState: Bool { listState.showsEmptyState(loaded: loaded, problem: problem) }
    /// The open topic: its chat on a phone, the selected row and its chat on iPad.
    @Published var selectedTopicID: String?
    /// Each topic's newest send note (queued, refused), shown under that topic's composer
    /// only: a receipt that lands after the reader moved to another topic stays with its own.
    @Published private(set) var sendNotes: [String: String] = [:]

    let target: String
    /// One conversation per topic (`TranscriptStore` keyed per agent and topic), kept while
    /// the page lives, so going back to a topic draws what was loaded at once.
    private var chats: [String: ChatModel] = [:]
    /// Each topic's composer draft (`draft(for:)`): not the mounted chat's, which the
    /// Terminal or the app going to the background unmounts.
    private var drafts: [String: TopicDraft] = [:]
    /// The list's refresh rounds: coalesced refreshes, and Start's wait for a list that
    /// started after the accept (herdrup#795).
    private let rounds = TopicsListRounds()
    /// Shared by one follow's stream and poll, never by its replacement.
    @MainActor private final class Subscription {
        var live = false
    }

    /// A guest polls this often while Topics is on screen (no event stream).
    static let pollSeconds: UInt64 = 15
    /// The owner's poll behind the event stream, for a missed event.
    static let backstopSeconds: UInt64 = 60
    /// The host caps a message at 32 KiB (`invalid_params` beyond it), as `agent.prompt`.
    static let maxMessageBytes = 32 * 1024
    /// Discovery's retry schedule (`TopicsDiscoveryBackoff.delays`). DEBUG: the UI tests'
    /// `HERDR_MOCK_TOPICS_DISCOVERY_SECONDS` shortens it, so a retry lands inside a test.
    static var discoverySchedule: [UInt64] {
        #if DEBUG
        if let seconds = UITestConfig.environment["HERDR_MOCK_TOPICS_DISCOVERY_SECONDS"]
            .flatMap(UInt64.init) { return [seconds] }
        #endif
        return TopicsDiscoveryBackoff.delays
    }

    /// DEBUG: the UI tests' `HERDR_MOCK_TOPICS_POLL_SECONDS` shortens the list poll (the mocks
    /// have no topics event stream), so a list change lands inside a test.
    static var mockPollSeconds: UInt64? {
        #if DEBUG
        return UITestConfig.environment["HERDR_MOCK_TOPICS_POLL_SECONDS"].flatMap(UInt64.init)
        #else
        return nil
        #endif
    }

    init(target: String) {
        self.target = target
        columnHidden = Self.restoresColumn && UserDefaults.standard.bool(forKey: Self.columnHiddenKey(target))
    }

    /// iPad: the topics column is folded away (the "Topics" toggle, ⌥⌘T), remembered per agent.
    @Published var columnHidden = false {
        didSet {
            guard columnHidden != oldValue else { return }
            UserDefaults.standard.set(columnHidden, forKey: Self.columnHiddenKey(target))
        }
    }

    private static func columnHiddenKey(_ target: String) -> String { "topics.columnHidden." + target }

    /// DEBUG: a screenshot mock (every UI test) opens with the column showing, whatever an
    /// earlier run on the same simulator folded, so each test starts from the same page.
    private static var restoresColumn: Bool {
        #if DEBUG
        return UITestConfig.environment["HERDR_SCREENSHOT_MOCK"] == nil
        #else
        return true
        #endif
    }

    func topic(_ id: String?) -> AgentTopic? {
        guard let id else { return nil }
        return topics.first { $0.id == id }
    }

    func chatModel(for topicID: String) -> ChatModel {
        if let model = chats[topicID] { return model }
        let model = ChatModel(target: target, topic: topicID)
        chats[topicID] = model
        return model
    }

    func sendNote(for topicID: String) -> String? { sendNotes[topicID] }

    /// The topics `agent.list` read from the session file (`topic_sessions`). Listed until the
    /// agent's first list answers, so the column is never just the Inbox while the agent is
    /// slow or busy; and while they exist, `topics_unsupported` is herdr not seeing the agent
    /// in its pane for a moment, not an agent without topics.
    func seed(sessions: [AgentTopicSession]) {
        listState.seed(sessions: sessions)
        if listState.sessionTopicsKnown { refused = false }
        if listState.topics != topics { topics = listState.topics }
    }

    /// Learns whether the agent offers topics (herdrup#758), on `TopicsDiscoveryBackoff`'s
    /// schedule: `topics_unsupported` stops for good; `topics_unreachable` (every omp agent
    /// without topics turned on), `agent_not_found` (an agent restarting), a timeout or a
    /// dropped connection ask again after 60 s, doubling to a 10 minute cap. The page restarts
    /// this when the agent's status or session changes and when a guest's share comes back,
    /// which starts the schedule over; for the owner (`eventsPaneID`) an `agent.topics.changed`
    /// for the pane does too, at once, even while a list is still on its way
    /// (`TopicsDiscoveryLoop.wake`, herdrup#767).
    func discover(client: HerdrClient, eventsPaneID: String? = nil) async {
        guard !offered, !refused else { return }
        let loop = TopicsDiscoveryLoop(schedule: Self.discoverySchedule) { [weak self] in
            await self?.listForDiscovery(client: client)
        }
        await withTaskGroup(of: Void.self) { group in
            if let eventsPaneID {
                group.addTask { await self.wakeDiscoveryOnTopicChanges(client: client, paneID: eventsPaneID, loop: loop) }
            }
            group.addTask { await loop.run() }
            // The loop ends the discovery; the event watcher goes with it.
            await group.next()
            group.cancelAll()
        }
    }

    private func wakeDiscoveryOnTopicChanges(client: HerdrClient, paneID: String, loop: TopicsDiscoveryLoop) async {
        do {
            for try await line in client.subscribeTopicChanges() {
                guard case .changed(let change) = line, change.paneID == paneID else { continue }
                loop.wake()
            }
        } catch {}
        // Refused or dropped: the schedule alone keeps asking. Stay until discovery ends.
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    }

    /// One list for discovery: nil when the agent answered, else why not.
    private func listForDiscovery(client: HerdrClient) async -> Error? {
        await refresh(client: client)
        if offered { return nil }
        return lastListError ?? AgentTopicsError.unreachable
    }

    /// Brings the list up to date. Concurrent calls coalesce into one more round.
    func refresh(client: HerdrClient) async {
        await rounds.refresh { [weak self] in await self?.refreshOnce(client: client) ?? false }
    }

    /// The header's Refresh is running: the list, then the open topic's chat.
    @Published private(set) var manualRefreshing = false

    func manualRefresh(client: HerdrClient) async {
        guard !manualRefreshing else { return }
        manualRefreshing = true
        defer { manualRefreshing = false }
        await refresh(client: client)
        if let topic = selectedTopicID {
            await chatModel(for: topic).manualRefresh(client: client)
        }
    }

    /// Why the newest list call failed, for discovery; nil after one succeeds.
    private var lastListError: Error?

    /// The page's Inbox chat: shown every list answer's open suggestions.
    private var inboxChat: ChatModel?
    /// The suggestions this reader started or set aside, in the topics list or the Inbox chat.
    private var settled = SettledTopicSuggestions()

    /// Ties the page's Inbox chat to this list. An open suggestion shows in the chat as soon as
    /// the list has it, before its transcript entry lands, and a Start or Not now in the chat
    /// settles the suggestion here too.
    func connect(inboxChat chat: ChatModel) {
        inboxChat = chat
        chat.onSuggestionSettled = { [weak self] id in self?.settle(id) }
        chat.setListedSuggestions(suggestions, reopened: [])
    }

    private func settle(_ suggestionID: String) {
        settled.settle(suggestionID, at: Date())
        suggestions.removeAll { $0.id == suggestionID }
        unticked.remove(suggestionID)
    }
    /// A topic a Start opened ended before its first turn while the reader was on it
    /// (`start_failed`, or gone from a list): the page goes back to the Inbox, where the
    /// suggestion shows open again.
    var onStartFailed: (@MainActor (String) -> Void)?
    /// The topics Start opened, and those that failed to start (herdrup#811).
    private var startWatch = TopicsStartWatch()

    /// One list call; true when the server answered authoritatively (fresh, not superseded).
    @discardableResult
    private func refreshOnce(client: HerdrClient) async -> Bool {
        var answered = false
        do {
            let requestedAt = Date()
            let list = try await client.agentTopicsList(target: target)
            let outcome = listState.apply(list)
            guard outcome != .ignoredOlder else {
                if !loaded { loaded = true }
                return false
            }
            if listState.topics != topics { topics = listState.topics }
            if listState.listAnswered != listAnswered { listAnswered = listState.listAnswered }
            // A topic Start opened that the list no longer has, never seen with a turn, ended
            // before its first turn, even when `start_failed` never reached this page (a guest;
            // the owner between subscriptions). A topic that ran a turn may just be out of scope.
            // Only judge against a fresh (non-stale) list: a stale cache may predate the start.
            if !list.stale, let ended = startWatch.endedSelection(selected: selectedTopicID, listed: listState.topics) {
                leaveFailedStart(ended)
            }
            if !list.agent.isEmpty, list.agent != agentName { agentName = list.agent }
            let listed = list.suggestions ?? []
            let reopened = settled.reopen(listedOpen: listed.map(\.id), stale: list.stale, requestedAt: requestedAt)
            let open = listed.filter { !settled.contains($0.id) }
            if outcome == .applied || !listed.isEmpty {
                // New proposals arrived: Organise has answered.
                if organiseWait.end(open: open.map(\.id), now: Date()) { finishOrganise() }
                if open != suggestions {
                    suggestions = open
                    unticked.formIntersection(open.map(\.id))
                }
                inboxChat?.setListedSuggestions(open, reopened: reopened)
                let served = list.suggestions != nil ? await client.advertisesTopicSuggestions() : false
                if suggestionsServed != served { suggestionsServed = served }
            }
            if !offered { offered = true }
            let pages = await client.advertisesTopicTranscripts()
            if topicTranscripts != pages { topicTranscripts = pages }
            refused = false
            lastListError = nil
            if problem != nil { problem = nil }
            answered = !list.stale
        } catch is CancellationError {
            return false
        } catch let refusal as AgentTopicsError {
            // The session file holds topics: a `topics_unsupported` is herdr not finding the
            // agent in its pane for a moment (a newer herdr says `topics_unreachable`).
            let error = refusal == .unsupported && listState.sessionTopicsKnown ? AgentTopicsError.unreachable : refusal
            lastListError = error
            if error.isPermanent {
                // Not an agent with topics (any more): the page goes back to Chat and Terminal.
                listState.resetFreshness()
                offered = false
                refused = true
                problem = nil
            } else {
                problem = Self.describe(error)
            }
        } catch {
            lastListError = error
            problem = Self.describe(error)
        }
        if !loaded { loaded = true }
        return answered
    }

    /// Keeps the list current while the page needs it (`TopicsFollow`): the owner's
    /// `agent.topics.changed` events for this pane with a slow backstop poll; a guest
    /// (`eventsPaneID` nil) polls.
    func follow(client: HerdrClient, eventsPaneID: String?) async {
        // Back on Topics after Organise's deadline: no stale spinner, even without a list.
        checkOrganiseClock()
        await refresh(client: client)
        guard !Task.isCancelled else { return }
        let subscription = Subscription()
        await withTaskGroup(of: Void.self) { group in
            if let eventsPaneID {
                group.addTask { await self.followEvents(client: client, paneID: eventsPaneID, subscription: subscription) }
            }
            group.addTask { await self.poll(client: client, subscription: subscription) }
        }
    }

    private func poll(client: HerdrClient, subscription: Subscription) async {
        while !Task.isCancelled {
            let seconds = Self.mockPollSeconds ?? (subscription.live ? Self.backstopSeconds : Self.pollSeconds)
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await refresh(client: client)
        }
    }

    private func followEvents(client: HerdrClient, paneID: String, subscription: Subscription) async {
        defer { subscription.live = false }
        while !Task.isCancelled {
            do {
                for try await line in client.subscribeTopicChanges() {
                    guard !Task.isCancelled else { return }
                    switch line {
                    case .started:
                        subscription.live = true
                    case .changed(let change) where change.paneID == paneID:
                        if change.reason == .startFailed { startFailed(topicID: change.topicID) }
                        await refresh(client: client)
                    default:
                        break
                    }
                }
            } catch is APIError {
                return   // the server refuses the subscription: the 15 s poll keeps up
            } catch {}
            subscription.live = false
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    // MARK: Actions

    /// Starts a topic with its title and first message, then opens it. Returns why it did not
    /// start, or nil.
    func create(client: HerdrClient, title: String, message: String) async -> String? {
        guard message.utf8.count <= Self.maxMessageBytes else { return Self.tooLong }
        do {
            let id = try await client.agentTopicsNew(target: target, title: title, message: message)
            let nowMs = UInt64(max(0, Date().timeIntervalSince1970 * 1000))
            if listState.insertOptimistic(id: id, title: title, nowUnixMs: nowMs) {
                topics = listState.topics
            }
            if !offered { offered = true }
            selectedTopicID = id
            Task { [weak self] in
                await self?.refresh(client: client)
            }
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    func rename(client: HerdrClient, topicID: String, title: String) async -> String? {
        await act(client: client) { try await client.agentTopicsRename(target: self.target, topicID: topicID, title: title) }
    }

    func close(client: HerdrClient, topicID: String) async -> String? {
        await act(client: client) { try await client.agentTopicsClose(target: self.target, topicID: topicID) }
    }

    func reopen(client: HerdrClient, topicID: String) async -> String? {
        await act(client: client) { try await client.agentTopicsReopen(target: self.target, topicID: topicID) }
    }

    private func act(client: HerdrClient, _ call: () async throws -> Void) async -> String? {
        do {
            try await call()
            await refresh(client: client)
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    /// Draws a message to one topic in its chat at once, as a Chat send does (the caller
    /// animates it), with the files going with it; `send` then sends it. Nil when its text
    /// alone is too long to send.
    func stage(topicID: String, text: String, author: TranscriptAuthor, files: [ComposerAttachment] = []) -> String? {
        sendNotes[topicID] = nil
        guard text.utf8.count <= Self.maxMessageBytes else {
            sendNotes[topicID] = Self.tooLong
            return nil
        }
        return chatModel(for: topicID).stageOutgoing(text: text, author: author, files: files)
    }

    /// Sends a staged message to its topic, in the one order that holds: the chat's preflight
    /// (it can show the send) before anything leaves, as the Inbox's composer checks before it
    /// posts (herdrup#853); then the size gate on `shortest`, the least the message can go
    /// out as, so a message that cannot fit posts no Gram (herdrup#863); then `attach`, which
    /// posts the files' Grams and gives the message as it goes out (nil when a file did not
    /// post); then the exact size gate on that message and `agent.topics.send`. The bubble
    /// settles as the topic's transcript shows it. False only when it surely did not reach
    /// the topic, so the caller may keep the draft for a retry.
    @discardableResult
    func send(client: HerdrClient, topicID: String, outgoingID id: String, text: String,
              shortest: String? = nil, attach: (@MainActor () async -> String?)? = nil) async -> Bool {
        let chat = chatModel(for: topicID)
        guard await chat.prepareOutgoing(id, client: client, requireSnapshot: true) else { return false }
        guard (shortest ?? text).utf8.count <= Self.maxMessageBytes else {
            chat.updateOutgoing(id, state: .notDelivered(Self.tooLong))
            sendNotes[topicID] = Self.tooLong
            return false
        }
        var message = text
        if let attach {
            guard let composed = await attach() else {
                chat.updateOutgoing(id, state: .notDelivered("Attachment upload did not complete."))
                return false
            }
            message = composed
        }
        // The message as it goes out, the files' download references included (herdrup#852):
        // herdr refuses one over the limit before the topic sees it.
        guard message.utf8.count <= Self.maxMessageBytes else {
            chat.updateOutgoing(id, state: .notDelivered(Self.tooLong))
            sendNotes[topicID] = Self.tooLong
            return false
        }
        chat.updateOutgoing(id, state: .sending, wireText: message)
        var reached = true
        do {
            let mode = try await client.agentTopicsSend(target: target, topicID: topicID, message: message)
            chat.updateOutgoing(id, state: .submitted)
            if mode == .queued { sendNotes[topicID] = "Queued: the topic reads it when its current turn ends." }
        } catch let error as AgentTopicsError {
            switch error {
            case .other(let api) where api.code == "invalid_params":
                // herdr refuses it before it reaches the agent (its size gate): surely not sent.
                chat.updateOutgoing(id, state: .notDelivered(Self.describe(error)))
                reached = false
            case .timeout, .other:
                // The agent may have taken it: no one-tap duplicate.
                chat.updateOutgoing(id, state: .unconfirmed)
            default:
                chat.updateOutgoing(id, state: .notDelivered(Self.describe(error)))
                reached = false
            }
            sendNotes[topicID] = Self.describe(error)
        } catch is CancellationError {
            chat.updateOutgoing(id, state: .unconfirmed)
            return true
        } catch {
            chat.updateOutgoing(id, state: .unconfirmed)
            sendNotes[topicID] = "Couldn't confirm delivery. Check the topic before sending again."
        }
        Task { await chat.refresh(client: client) }
        await refresh(client: client)
        return reached
    }

    /// Each topic's composer draft, kept while the page lives (herdrup#854).
    func draft(for topicID: String) -> TopicDraft {
        if let draft = drafts[topicID] { return draft }
        let draft = TopicDraft()
        #if DEBUG
        // UI tests: a caption this many bytes long, too long to type (herdrup#863).
        if let bytes = UITestConfig.environment["HERDR_MOCK_TOPICS_DRAFT_BYTES"].flatMap(Int.init) {
            draft.reply = String(repeating: "x", count: bytes)
        }
        #endif
        drafts[topicID] = draft
        return draft
    }

    private static let tooLong = "Messages are limited to 32 KB. Send it in parts."

    // MARK: Suggestions and Organise

    /// Asks the agent to propose topics from its Inbox (`agent.topics.organise`). It answers at
    /// once; the proposals arrive as open suggestions, ticked, at the top of the list. Nothing
    /// reports a turn that proposed nothing: Organise shows as running until a new proposal
    /// or for 3 minutes (`TopicsOrganiseWait`).
    func organise(client: HerdrClient) async {
        guard !organising else { return }
        organising = true
        organiseNote = nil
        organiseWait.start(at: Date(), open: suggestions.map(\.id))
        do {
            let queued = try await client.agentTopicsOrganise(target: target)
            organiseNote = queued ? "Organise starts when the agent's current turn ends."
                                  : "The agent is reading the Inbox to propose topics."
        } catch {
            organiseWait.stop()
            organising = false
            organiseNote = (error as? AgentTopicsError) == .organiseRunning
                ? "The agent is already organising." : Self.describe(error)
            return
        }
        // Proposals came in while the call was answering: Organise is already over.
        guard organiseWait.isRunning else {
            organiseNote = nil
            return
        }
        let seconds = organiseWait.timeout
        organiseExpiry?.cancel()
        organiseExpiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((seconds + 0.5) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.checkOrganiseClock()
        }
        await refresh(client: client)
    }

    /// Organise's deadline passed with no new proposal: it is over.
    private func checkOrganiseClock() {
        if organiseWait.end(open: nil, now: Date()) { finishOrganise() }
    }

    private func finishOrganise() {
        organiseExpiry?.cancel()
        organiseExpiry = nil
        organising = false
        organiseNote = nil
    }

    /// Organise's timeout. DEBUG: the UI tests' `HERDR_MOCK_TOPICS_ORGANISE_SECONDS` shortens it.
    static var organiseTimeout: TimeInterval {
        #if DEBUG
        if let seconds = UITestConfig.environment["HERDR_MOCK_TOPICS_ORGANISE_SECONDS"]
            .flatMap(TimeInterval.init) { return seconds }
        #endif
        return TopicsOrganiseWait.defaultTimeout
    }

    /// Whether a proposal is ticked (all are, until the reader unticks one).
    func isTicked(_ suggestionID: String) -> Bool { !unticked.contains(suggestionID) }

    func toggleTick(_ suggestionID: String) {
        if unticked.contains(suggestionID) { unticked.remove(suggestionID) } else { unticked.insert(suggestionID) }
    }

    var tickedCount: Int { suggestions.filter { isTicked($0.id) }.count }

    /// Create N topics: starts a topic from each ticked proposal and dismisses the rest. Returns
    /// why one did not go through, or nil.
    func createTicked(client: HerdrClient) async -> String? {
        await settleProposals(client: client, accepting: Set(suggestions.filter { isTicked($0.id) }.map(\.id)))
    }

    /// Not now: dismisses every proposal.
    func dismissProposals(client: HerdrClient) async -> String? {
        await settleProposals(client: client, accepting: [])
    }

    private func settleProposals(client: HerdrClient, accepting: Set<String>) async -> String? {
        guard !settling else { return nil }
        settling = true
        defer { settling = false }
        var failure: String?
        for suggestion in suggestions {
            do {
                if accepting.contains(suggestion.id) {
                    _ = try await client.agentTopicsAcceptSuggestion(target: target, suggestionID: suggestion.id)
                } else {
                    try await client.agentTopicsDismissSuggestion(target: target, suggestionID: suggestion.id)
                }
            } catch AgentTopicsError.alreadyAccepted, AgentTopicsError.suggestionNotFound {
                // someone else got there first
            } catch is CancellationError {
                return nil
            } catch {
                failure = failure ?? Self.describe(error)
                continue
            }
            settled.settle(suggestion.id, at: Date())
        }
        suggestions.removeAll { settled.contains($0.id) }
        unticked = []
        await refresh(client: client)
        return failure
    }

    /// Opens a topic by id (a suggestion's Start, its "Continued in topic" line), as soon as
    /// the list has it, from any round (`TopicsListRounds.waitUntilListed`): the round in
    /// flight may predate the accept, and a failed list keeps the old one (herdrup#795, #806).
    /// False when a list from after this call answered without it (a start that failed puts
    /// the suggestion back to open), or when it is still missing after the bounded rounds:
    /// the caller stays where it is.
    @discardableResult
    func open(topicID: String, client: HerdrClient) async -> Bool {
        let listed = await rounds.waitUntilListed(isListed: { topic(topicID) != nil }) { [weak self] in
            await self?.refreshOnce(client: client) ?? false
        }
        guard listed else { return false }
        selectedTopicID = topicID
        return true
    }

    /// Opens the topic a suggestion's Start (or its "Continued in topic" line) names, unless
    /// that topic's start failed (`start_failed`): then the caller stays on the Inbox.
    func openStarted(topicID: String, client: HerdrClient) async -> Bool {
        guard await open(topicID: topicID, client: client) else { return false }
        guard !startWatch.hasFailed(topicID) else {
            selectedTopicID = nil
            return false
        }
        if let listed = topic(topicID) { startWatch.didOpen(listed) }
        return true
    }

    /// `start_failed`: the topic ended before its first turn and the suggestion is open again
    /// (the agent writes its own note into the Inbox). A reader on that topic leaves it.
    private func startFailed(topicID: String) {
        startWatch.didFail(topicID)
        guard !topicID.isEmpty, selectedTopicID == topicID else { return }
        leaveFailedStart(topicID)
    }

    private func leaveFailedStart(_ topicID: String) {
        selectedTopicID = nil
        onStartFailed?(topicID)
    }

    static func describe(_ error: Error) -> String {
        guard let error = error as? AgentTopicsError else { return "Couldn't reach the agent." }
        switch error {
        case .unreachable: return "Agent not reachable"
        case .timeout: return "The agent didn't answer in time."
        case .rejected(let reason): return reason.isEmpty ? "The agent refused." : "The agent refused: \(reason)"
        case .topicNotFound: return "This topic is gone."
        case .agentNotFound: return "This agent is gone."
        case .unsupported, .notAdvertised: return "This agent has no topics."
        case .suggestionsNotAdvertised: return "This server doesn't suggest topics."
        case .suggestionNotFound: return "That suggestion is gone."
        case .alreadyAccepted: return "Someone already started that topic."
        case .organiseRunning: return "The agent is already organising."
        case .seedTooLarge:
            return "The earlier messages are too long to copy into a new topic. Try again, or start the topic without them."
        case .topicsDisabled: return "Topics are off for this agent."
        case .invalidMessageIDs: return "The agent's picked messages are no longer in its conversation."
        case .other(let api): return api.message
        }
    }
}

// MARK: - Status

/// A topic's status as plain muted text ("Working", "Idle · 1 queued", "Closed") after its mark
/// (owner picks 2026-11-24, item 12, Apple clean): the activity spinner while it works, a 7 pt
/// faint dot while idle, no mark otherwise.
struct TopicStatusText: View {
    let topic: AgentTopic
    var size: CGFloat = 13

    /// The status as words ("Working", "Idle · 2 queued"), nil for a state this app does not
    /// know. Also the topic row's accessibility value.
    static func text(for topic: AgentTopic) -> String? {
        let label: String
        switch topic.state {
        case .starting: label = "Starting"
        case .running: label = "Working"
        case .idle: label = "Idle"
        case .dead: label = "Stopped"
        case .closed: label = "Closed"
        case .unknown: return nil
        }
        return topic.queued > 0 ? "\(label) · \(topic.queued) queued" : label
    }

    var body: some View {
        if let text = Self.text(for: topic) {
            HStack(spacing: 5) {
                if topic.state.isWorking {
                    ActivitySpinner()
                } else if topic.state == .idle {
                    Circle().fill(Palette.textFaint).frame(width: 7, height: 7)
                }
                Text(text).font(Typography.app(size)).foregroundStyle(Palette.textDim).lineLimit(1)
            }
            .fixedSize()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("topic-status-\(topic.id)")
        }
    }
}

/// The faint "·" between a status and what follows it.
private struct TopicsSeparator: View {
    var size: CGFloat = 13

    var body: some View {
        Text("·").font(Typography.app(size)).foregroundStyle(Palette.textFaint)
            .padding(.horizontal, 5)
            .accessibilityHidden(true)
    }
}

/// The 1 × 18 pt rule between the header's parts ("‹ Inbox" | the title).
private struct TopicsHeaderRule: View {
    var body: some View {
        Rectangle().fill(Palette.hairline).frame(width: 1, height: 18)
    }
}

/// iPad, column folded (owner picks 2026-11-24, item 15, Apple clean): a "Topics" compact capsule
/// with the sidebar glyph at the left of the header brings the column back; its ⌥⌘T hint is faint
/// text beside it.
private struct TopicsColumnShowButton: View {
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: action) {
                HStack(spacing: 6) {
                    Image(systemName: "sidebar.left").font(.system(size: 13, weight: .medium))
                    Text("Topics")
                }
            }
            .buttonStyle(.capsule(.secondary, .compact))
            .accessibilityLabel("Show topics")
            .accessibilityIdentifier("topics-column-show")
            Text("⌥⌘T").font(Typography.app(12)).tracking(0.5).foregroundStyle(Palette.textFaint)
                .accessibilityHidden(true)
        }
    }
}

/// The design's sizes: iPad's column as the owner picked it on 2026-11-24 (item 11, Apple clean:
/// herdrup-desktop src/topics.css), and iPhone's list screen (`compact`), which keeps its large
/// title and sizes.
private struct TopicsMetrics {
    let compact: Bool

    var headHeight: CGFloat { compact ? 52 : 50 }
    var heading: Font { compact ? Typography.app(28, .bold) : Typography.app(17, .semibold) }
    var searchHeight: CGFloat { compact ? 36 : 30 }
    var searchFont: CGFloat { compact ? 16 : 14 }
    var searchRadius: CGFloat { compact ? 10 : 9 }
    var rowTitle: CGFloat { compact ? 16 : 15 }
    var rowLine: CGFloat { compact ? 14 : 13 }
    var rowTime: CGFloat { compact ? 14 : 12 }
    var section: CGFloat { compact ? 14 : 12 }
    var sectionTop: CGFloat { compact ? 16 : 14 }
}

// MARK: - The page's follow

/// The page's one follow of its agent's topics, while Topics shows or the Inbox chat needs the
/// agent's suggestions. Going between them keeps it, so a list call on its way is not cancelled
/// (herdrup#1591).
struct TopicsFollow: ViewModifier {
    let client: HerdrClient
    @ObservedObject var model: TopicsModel
    /// The pane id to follow topic events for (owner); nil for a guest, who polls.
    let eventsPaneID: String?
    let showsInboxChat: Bool
    let showsTopics: Bool

    func body(content: Content) -> some View {
        let active = showsTopics || (showsInboxChat && model.suggestionsServed)
        content
            .task(id: active ? model.target : nil) {
                guard active else { return }
                await model.follow(client: client, eventsPaneID: eventsPaneID)
            }
            // Topics opened or closed under a running follow: the list is asked for at once.
            .onChange(of: [active, showsTopics]) { was, now in
                guard was[0], now[0] else { return }
                Task { await model.refresh(client: client) }
            }
    }
}

// MARK: - The Topics view

/// The Topics view of one agent's page: the list, and the open topic's chat. Hosted by the
/// owner's page and the guest's page alike.
struct TopicsPane: View {
    let client: HerdrClient
    @ObservedObject var model: TopicsModel
    let viewer: ChatViewer
    /// The pane id the open topic's chat follows events for (owner); nil for a guest.
    let eventsPaneID: String?
    /// The Topics view is the front, visible view.
    let isActive: Bool
    /// The agent can change its topics now (a guest's share is running).
    let live: Bool
    /// True when a sheet outside `TopicChat` (e.g. pane-level Prompt History) covers the composer.
    /// Gates DJI Mic hardware registration without affecting `isActive` or sheet lifetimes.
    var isHardwareCovered: Bool = false
    /// The Inbox row's second line: what the agent is doing in its own conversation.
    let inboxPreview: String?
    /// The Inbox is the open conversation: the host draws it (the page's own chat and composer),
    /// so only the column (iPad) or the panel over it (iPhone) draws here (owner, 2026-12-06).
    var showsInbox = false
    /// Opens the agent's own conversation.
    let onOpenInbox: () -> Void
    let onOpenTerminal: () -> Void
    /// The host's column toggle (the page's Topics switch); nil folds the column here.
    var onToggleColumn: (() -> Void)? = nil
    /// Opens Settings directly on the Voice page (e.g. from the Listen setup notice).
    var onOpenVoiceSettings: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// iPad: the topics column's width. The desktop's 320 (Apple clean's 299 widened).
    static let columnWidth: CGFloat = 320
    /// The narrowest conversation kept beside the column, with a readable transcript and its
    /// composer. A 13" iPad in portrait with the default Agents sidebar (about 624 pt of pane)
    /// keeps the column (about 300 pt left); an 11" one (336 pt of pane, 15 pt left) or the
    /// widest sidebar lays Topics out as on iPhone.
    static let minimumConversationWidth: CGFloat = 280

    var body: some View {
        let regular = sizeClass == .regular
        // One column for the Inbox and every topic (iPad): choosing a row swaps only the
        // conversation beside it, so the list keeps its search and scroll.
        HStack(spacing: 0) {
            // Folded, the column is gone entirely; "Topics ⌥⌘T" in the header brings it back.
            if regular && !model.columnHidden {
                column
            }
            conversation(regular: regular)
        }
        .movesAtOnce(value: model.columnHidden, reduceMotion: reduceMotion)
        .frame(maxHeight: .infinity, alignment: .top)
        .background { columnShortcut }
        .overlay(alignment: .topLeading) { subscribersProbe }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("topics-view")
        // The page follows a live agent's list (`TopicsFollow`); any other is asked for once.
        .task(id: isActive && !live) {
            guard isActive, !live else { return }
            await model.refresh(client: client)
        }
    }

    #if DEBUG
    @State private var subscribers = 0
    #endif

    /// For the UI tests (DEBUG, topics mock): `topics-subscribers`, how many
    /// `agent.topics.changed` streams the page holds open, as a LABEL.
    @ViewBuilder
    private var subscribersProbe: some View {
        #if DEBUG
        if TopicsMock.startFailsAfter != nil {
            Color.clear
                .frame(width: 1, height: 1)
                .accessibilityElement()
                .accessibilityIdentifier("topics-subscribers")
                .accessibilityLabel("\(subscribers)")
                .allowsHitTesting(false)
                .task {
                    while !Task.isCancelled {
                        subscribers = TopicsMock.owner.subscriberCount
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                }
        }
        #endif
    }

    /// iPad: the list and its hairline, `columnWidth` + 1 wide.
    private var column: some View {
        HStack(spacing: 0) {
            TopicsList(client: client, model: model, inboxPreview: inboxPreview,
                       highlightsSelection: true, inboxSelected: showsInbox, compact: false,
                       onOpenInbox: onOpenInbox, onToggleColumn: toggleColumn)
                .frame(width: Self.columnWidth)
            Rectangle().fill(Palette.hairlineQuiet).frame(width: 1)
        }
        .background(Palette.groundMachine)
        .transition(reduceMotion || !AppMotion.allowed
            ? AppMotion.opacityTransition
            : .move(edge: .leading).combined(with: .opacity))
    }

    /// Beside the column (iPad) or alone (iPhone): the open topic's conversation, or what shows
    /// without one. The open conversation is this slot's first branch in every layout, so a
    /// layout change (the Agents sidebar resized across the column's fit, a size-class change)
    /// swaps only the chrome around it: the chat keeps its place in the transcript, its focus
    /// and its draft (post-merge review of #1139).
    @ViewBuilder private func conversation(regular: Bool) -> some View {
        // iPad with the Inbox open: only the column; the Inbox beside it is the page's own chat.
        if let topic = model.topic(model.selectedTopicID), !(regular && showsInbox) {
            chat(topic, compact: !regular)
                .background(Palette.groundMachine)
        } else if regular {
            if !showsInbox {
                placeholder
            }
        } else if showsInbox {
            panel
        } else {
            TopicsList(client: client, model: model, inboxPreview: inboxPreview,
                       highlightsSelection: false, compact: true,
                       onOpenInbox: onOpenInbox, onToggleColumn: nil)
                .background(Palette.groundMachine)
        }
    }

    /// iPad, no topic open: what to do, with the column's show button when it is folded.
    private var placeholder: some View {
        VStack(spacing: 0) {
            if model.columnHidden {
                HStack(spacing: 12) {
                    TopicsColumnShowButton(action: toggleColumn)
                    Spacer(minLength: 0)
                }
                .frame(height: 48).padding(.horizontal, 16)
                .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
            }
            Text(model.topics.isEmpty ? "No topics yet." : "Choose a topic.")
                .font(Typography.app(14)).foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center).padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("topics-placeholder")
        }
        .background(Palette.groundMachine)
    }

    /// iPhone, the Inbox open: the list as a panel from the leading edge over it, the Inbox
    /// dimmed beside it. A tap on the Inbox puts the panel away.
    private var panel: some View {
        ZStack(alignment: .leading) {
            Palette.scrim
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpenInbox)
                .accessibilityElement()
                .accessibilityLabel("Close topics")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onOpenInbox() }
                .accessibilityIdentifier("topics-panel-scrim")
            TopicsList(client: client, model: model, inboxPreview: inboxPreview,
                       highlightsSelection: true, inboxSelected: true, compact: true,
                       onOpenInbox: onOpenInbox, onToggleColumn: nil)
                .background(Palette.groundMachine)
                .overlay(alignment: .trailing) { Rectangle().fill(Palette.hairlineQuiet).frame(width: 1) }
                .containerRelativeFrame(.horizontal) { width, _ in min(width * 0.86, 360) }
        }
    }

    private func toggleColumn() {
        if let onToggleColumn {
            onToggleColumn()
            return
        }
        withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
            model.columnHidden.toggle()
        }
    }

    /// ⌥⌘T folds and unfolds the column from a hardware keyboard, either way.
    private var columnShortcut: some View {
        Button(action: toggleColumn) { Text("") }
            .keyboardShortcut("t", modifiers: [.command, .option])
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func chat(_ topic: AgentTopic, compact: Bool) -> some View {
        TopicChat(client: client, model: model, chat: model.chatModel(for: topic.id), topic: topic,
                  viewer: viewer, eventsPaneID: eventsPaneID,
                  isActive: isActive && scenePhase.mountsChat, live: live,
                  isHardwareCovered: isHardwareCovered,
                  showsBack: compact,
                  onOpenInbox: onOpenInbox,
                  onShowColumn: !compact && model.columnHidden ? toggleColumn : nil,
                  onOpenTerminal: onOpenTerminal, onOpenVoiceSettings: onOpenVoiceSettings,
                  draft: model.draft(for: topic.id))
            .id(topic.id)
    }
}

/// The topics column: Organise and New topic, search, the Inbox pinned first, then the topics
/// by last activity in day sections, and the closed ones last.
private struct TopicsList: View {
    let client: HerdrClient
    @ObservedObject var model: TopicsModel
    let inboxPreview: String?
    /// iPad: the open topic's row is filled `surfaceRaised`, rounded, as the design draws it.
    let highlightsSelection: Bool
    /// The Inbox is the open conversation: its row is filled like an open topic's.
    var inboxSelected = false
    /// iPhone: the list is its own screen, with a large "Topics" heading.
    let compact: Bool
    let onOpenInbox: () -> Void
    /// iPad: the column's toggle (it folds the column away); nil on iPhone.
    let onToggleColumn: (() -> Void)?

    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var composing = false
    @State private var showingAbout = false
    @State private var renaming: AgentTopic?
    @State private var renameTitle = ""
    @State private var actionNote: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var metrics: TopicsMetrics { TopicsMetrics(compact: compact) }

    private var shown: [AgentTopic] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.topics }
        return model.topics.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || ($0.lastActivity?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    /// One line of the list: a section heading or a topic. Flat, with each topic keyed by its
    /// own id whatever section it is in: with nested per-section ForEach, a topic that moved
    /// section (closed, reopened) kept drawing its old row in the lazy stack.
    private enum Line: Identifiable {
        case heading(String)
        case topic(AgentTopic)

        var id: String {
            switch self {
            case .heading(let title): return "heading:" + title
            case .topic(let topic): return "topic:" + topic.id
            }
        }

        var topicID: String? {
            if case .topic(let topic) = self { return topic.id }
            return nil
        }
    }

    /// Open topics by day (Today, This week, Earlier), then Closed: sentence-case labels.
    private var lines: [Line] {
        let calendar = Calendar.current
        let now = GramDates.clockNow()
        let startOfToday = calendar.startOfDay(for: now)
        let weekAgo = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        var today: [AgentTopic] = [], week: [AgentTopic] = [], earlier: [AgentTopic] = [], closed: [AgentTopic] = []
        for topic in shown {
            if topic.state == .closed {
                closed.append(topic)
                continue
            }
            let date = Date(timeIntervalSince1970: Double(topic.activityUnixMs) / 1000)
            if date >= startOfToday { today.append(topic) }
            else if date >= weekAgo { week.append(topic) }
            else { earlier.append(topic) }
        }
        return [("Today", today), ("This week", week), ("Earlier", earlier), ("Closed", closed)]
            .filter { !$0.1.isEmpty }
            .flatMap { title, topics in [Line.heading(title)] + topics.map(Line.topic) }
    }

    private func isSelected(_ topicID: String?) -> Bool {
        highlightsSelection && topicID != nil && model.selectedTopicID == topicID
    }

    /// The hairline above a topic row: only between two rows, and never touching the
    /// selected row's rounded fill.
    private func ruled(_ index: Int, in lines: [Line]) -> Bool {
        guard index > 0, let current = lines[index].topicID, let previous = lines[index - 1].topicID else {
            return false
        }
        return !isSelected(current) && !isSelected(previous)
    }

    var body: some View {
        let lines = self.lines
        VStack(spacing: 0) {
            head
            searchField
            if let note = actionNote ?? model.listedProblem {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    StatusDot(.died)
                    Text(note).font(Typography.app(12)).foregroundStyle(Palette.text).lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("topics-problem")
            } else if let note = model.organiseNote {
                Text(note).font(Typography.app(12)).foregroundStyle(Palette.textDim).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 6)
                    .accessibilityIdentifier("topics-organise-note")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    inboxRow
                    if !model.suggestions.isEmpty && search.isEmpty {
                        proposals
                    }
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        switch line {
                        case .heading(let title):
                            sectionLabel(title)
                        case .topic(let topic):
                            row(topic, ruled: ruled(index, in: lines))
                        }
                    }
                    if model.showsEmptyState {
                        Text("No topics yet.")
                            .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                            .padding(.horizontal, 10).padding(.top, 16)
                            .accessibilityIdentifier("topics-empty")
                    } else if !search.isEmpty && shown.isEmpty {
                        Text("No topic matches.")
                            .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                            .padding(.horizontal, 10).padding(.top, 16)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .accessibilityIdentifier("topics-list")
            if !model.suggestions.isEmpty {
                proposalsBar
            }
        }
        .sheet(isPresented: $composing) {
            NewTopicSheet { title, message in
                await model.create(client: client, title: title, message: message)
            }
        }
        .coversChat(composing || renaming != nil)
        .alert("Rename topic", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameTitle)
                .accessibilityIdentifier("topics-rename-field")
            Button("Rename") {
                guard let topic = renaming else { return }
                let title = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                renaming = nil
                guard !title.isEmpty, title != topic.title else { return }
                Task { actionNote = await model.rename(client: client, topicID: topic.id, title: title) }
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    /// Topics … [fold | Organise | New topic | About] (owner, 2026-12-06): the actions are icons in
    /// one glass capsule, as the agents sidebar's bar draws them (`SectionBarCapsule`).
    private var head: some View {
        HStack(spacing: 8) {
            Text("Topics").font(metrics.heading).foregroundStyle(Palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            SectionBarCapsule {
                if let onToggleColumn {
                    SectionBarButton(icon: "sidebar.left", label: "Hide topics",
                                     identifier: "topics-column-toggle", help: "Hide topics (⌥⌘T)",
                                     action: onToggleColumn)
                }
                if model.suggestionsServed {
                    organiseButton
                }
                SectionBarButton(icon: "plus", label: "New topic", identifier: "topics-new") { composing = true }
                aboutButton
            }
            .fixedSize()
        }
        .frame(minHeight: metrics.headHeight)
        .padding(.horizontal, 16)
    }

    /// The agent proposes topics from its Inbox (proposal 3). While it works, a spinner takes
    /// the glyph's place in the same slot.
    private var organiseButton: some View {
        Button { Task { await model.organise(client: client) } } label: {
            ZStack {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Palette.text)
                    .opacity(model.organising ? 0 : 1)
                if model.organising { Spinner(diameter: 14, lineWidth: 1.5) }
            }
            .sectionBarSlot()
        }
        .buttonStyle(.barIcon)
        .hoverEffect(.highlight)
        .disabled(model.organising)
        .accessibilityLabel("Organise topics")
        .accessibilityIdentifier("topics-organise")
        .help("Organise topics")
    }

    /// "Search topics" after a magnifying glass (owner picks 2026-11-24, item 11).
    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: metrics.searchFont - 1, weight: .medium))
                .foregroundStyle(Palette.textFaint)
                .accessibilityHidden(true)
            TextField("", text: $search, prompt: Text("Search topics").foregroundColor(Palette.textFaint))
                .textFieldStyle(.plain)
                .font(Typography.app(metrics.searchFont))
                .foregroundStyle(Palette.text)
                .tint(Palette.text)
                .focused($searchFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("topics-search-field")
                // Esc (a hardware keyboard) clears the search.
                .clearsOnEscape($search)
        }
        .padding(.horizontal, compact ? 10 : 9)
        .frame(height: metrics.searchHeight)
        .background(RoundedRectangle(cornerRadius: metrics.searchRadius).fill(Palette.surface))
        .overlay {
            if searchFocused {
                RoundedRectangle(cornerRadius: metrics.searchRadius)
                    .strokeBorder(Palette.brand, lineWidth: DesignTokens.Size.hairline)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { searchFocused = true }
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    /// "Today", "This week", "Closed": sentence case, muted.
    private func sectionLabel(_ title: String) -> some View {
        Text(title).font(Typography.app(metrics.section, .semibold)).foregroundStyle(Palette.textDim)
            .padding(.horizontal, 10).padding(.top, metrics.sectionTop).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    /// The agent's own conversation, pinned first, as a row like the topics: it opens the
    /// agent's own chat, filled like an open topic while it is the open conversation.
    private var inboxRow: some View {
        let selected = highlightsSelection && inboxSelected
        return Button(action: onOpenInbox) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Inbox").font(Typography.app(metrics.rowTitle, .semibold)).foregroundStyle(Palette.text)
                if let preview = inboxPreview, !preview.isEmpty {
                    Text(preview)
                        .font(Typography.app(metrics.rowLine)).foregroundStyle(Palette.textDim).lineLimit(1)
                }
            }
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Palette.surfaceRaised : Color.clear))
            .animation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.14), value: selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("topics-inbox-row")
    }

    /// The agent's proposals, in the list itself above the topics (proposal 3): each ticked
    /// until the reader unticks it, with its message count and the agent's reason. Ticking picks
    /// topics to create, never messages: the agent picked those.
    private var proposals: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionLabel(model.agentName.isEmpty ? "Suggested by the agent" : "Suggested by \(model.agentName)")
                .accessibilityIdentifier("topics-proposals-heading")
            ForEach(model.suggestions) { suggestion in
                proposalRow(suggestion)
            }
        }
    }

    private func proposalRow(_ suggestion: AgentTopicSuggestion) -> some View {
        let ticked = model.isTicked(suggestion.id)
        let title = suggestion.title.isEmpty ? "Untitled topic" : suggestion.title
        return Button {
            AppHaptics.selection()
            model.toggleTick(suggestion.id)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                // The tick is a working control: it picks the topics Create makes.
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(ticked ? Palette.text : Palette.textFaint)
                    .contentTransition(AppMotion.symbolReplace(reduceMotion: reduceMotion))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: ticked)
                    .frame(width: 22, height: 22)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(title).font(Typography.app(metrics.rowTitle, .semibold))
                            .foregroundStyle(ticked ? Palette.text : Palette.textDim)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if suggestion.messageCount > 0 {
                            Text(suggestion.messageCount == 1 ? "1 message" : "\(suggestion.messageCount) messages")
                                .font(Typography.app(metrics.rowTime)).foregroundStyle(Palette.textFaint)
                                .fixedSize()
                        }
                    }
                    if !suggestion.reason.isEmpty {
                        Text(suggestion.reason).font(Typography.app(metrics.rowLine)).foregroundStyle(Palette.textDim)
                            .lineLimit(2)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.settling)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(ticked ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel(title)
        .accessibilityValue([ticked ? "Ticked" : "Not ticked", suggestion.reason]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("topics-proposal-\(suggestion.id)")
    }

    /// Not now · Create N topics under the list while there are proposals (owner picks 2026-11-24,
    /// item 13: Apple clean dimensions, curved like Before): a quiet 55 pt bar with a hairline on
    /// top, Not now a secondary capsule and Create N topics the filled one.
    private var proposalsBar: some View {
        let count = model.tickedCount
        let createLabel: String = count == 1 ? "Create 1 topic" : "Create \(count) topics"
        return HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button("Not now") {
                Task { actionNote = await model.dismissProposals(client: client) }
            }
            .buttonStyle(.capsule(.secondary, .compact))
            .accessibilityIdentifier("topics-proposals-dismiss")
            Button(createLabel) {
                Task { actionNote = await model.createTicked(client: client) }
            }
            .buttonStyle(.capsule(.filled, .compact))
            .disabled(count == 0)
            .accessibilityIdentifier("topics-proposals-create")
        }
        .disabled(model.settling)
        .padding(.horizontal, 16)
        .frame(height: 55)
        // The desktop's quiet fill: the surface at 55 % over the ground.
        .background { Palette.surface.opacity(0.55).background(Palette.ground) }
        .overlay(alignment: .top) { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
    }

    private func row(_ topic: AgentTopic, ruled: Bool) -> some View {
        let selected = isSelected(topic.id)
        let closed = topic.state == .closed
        return Button {
            model.selectedTopicID = topic.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(topic.title.isEmpty ? "Untitled topic" : topic.title)
                        .font(Typography.app(metrics.rowTitle, closed ? .medium : .semibold))
                        .foregroundStyle(closed ? Palette.textDim : Palette.text)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if topic.activityUnixMs > 0 {
                        Text(GramDates.rowTime(for: Date(timeIntervalSince1970: Double(topic.activityUnixMs) / 1000)))
                            .font(Typography.app(metrics.rowTime)).monospacedDigit().foregroundStyle(Palette.textFaint)
                            .fixedSize()
                    }
                }
                // "Working · Drawing the waiting state…": the status in words, then the last step.
                HStack(spacing: 0) {
                    TopicStatusText(topic: topic, size: metrics.rowLine)
                    if let activity = topic.lastActivity, !activity.isEmpty {
                        if TopicStatusText.text(for: topic) != nil {
                            TopicsSeparator(size: metrics.rowLine)
                        }
                        Text(activity).font(Typography.app(metrics.rowLine)).foregroundStyle(Palette.textDim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Palette.surfaceRaised : Color.clear))
            .animation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.14), value: selected)
            .overlay(alignment: .top) {
                if ruled { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1).padding(.horizontal, 10) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The title is the row's name; its status and last activity are its value.
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(topic.title.isEmpty ? "Untitled topic" : topic.title)
        .accessibilityValue([TopicStatusText.text(for: topic), topic.lastActivity]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityIdentifier("topic-row-\(topic.id)")
        .stableContextMenu {
            StableMenuItem("Rename…", systemImage: "pencil") {
                renameTitle = topic.title
                renaming = topic
            }
            if topic.state == .closed {
                StableMenuItem("Reopen", systemImage: "arrow.uturn.backward") {
                    Task { actionNote = await model.reopen(client: client, topicID: topic.id) }
                }
            } else {
                StableMenuItem("Close", systemImage: "archivebox") {
                    Task { actionNote = await model.close(client: client, topicID: topic.id) }
                }
            }
        }
    }
}

extension TopicsList {
    /// About topics (owner picks 2026-11-24, item 11): what topics are, the last icon in the
    /// header's capsule. A bottom sheet on iPhone, a popover pointing at it on iPad.
    private var aboutButton: some View {
        Button { showingAbout = true } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Palette.text)
                .sectionBarSlot()
        }
        .buttonStyle(.barIcon)
        .hoverEffect(.highlight)
        .accessibilityLabel("About topics")
        .accessibilityIdentifier("topics.about")
        .help("About topics")
        .popover(isPresented: $showingAbout, arrowEdge: .top) {
            AboutTopicsView()
                // iPad: a popover about 320 wide on the raised surface; iPhone: a sheet.
                .frame(idealWidth: 320, idealHeight: 560)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
        }
        .coversChat(showingAbout)
    }
}

/// "About topics": what a topic is, the Inbox, parallel work and closing.
private struct AboutTopicsView: View {
    @Environment(\.dismiss) private var dismiss

    /// Heading, then its text.
    private static let sections: [[String]] = [
        ["One subject each",
         "Topics are separate conversations with the same agent, one per subject (for example \"Q4 board pack\"). Each keeps its own history, so subjects don't mix."],
        ["The Inbox",
         "The Inbox is the agent's main conversation. Messages from outside (other agents, Gram, reviews) arrive there. Replies to something a topic started go back to that topic."],
        ["Working in parallel",
         "Several topics can work at the same time. A topic can look at another topic's conversation, and the Inbox knows what every topic is doing."],
        ["Closing",
         "Closing a topic keeps everything: it writes a closing note, and you can reopen it later. Nothing is deleted."],
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(Self.sections, id: \.self) { section in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(section[0]).font(Typography.app(15, .semibold)).foregroundStyle(Palette.text)
                            Text(section[1]).font(Typography.app(14)).foregroundStyle(Palette.textDim)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Palette.surfaceRaised.ignoresSafeArea())
            .navigationTitle("About topics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("topics-about-done")
                }
            }
        }
        .accessibilityIdentifier("topics-about-sheet")
    }
}

/// New topic: a title and the first message, which starts its first turn.
private struct NewTopicSheet: View {
    /// Starts the topic; returns why it did not start, or nil.
    let start: (_ title: String, _ message: String) async -> String?

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var message = ""
    @State private var starting = false
    @State private var problem: String?
    @FocusState private var focus: Field?

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                FormField("Title") {
                    TextField("e.g. Q4 board pack", text: $title)
                        .accessibilityIdentifier("topics-new-title")
                        .focused($focus, equals: .title)
                        .herdrField(focused: focus == .title)
                }
                FormField("First message", error: problem) {
                    TextField("What should this topic work on?", text: $message, axis: .vertical)
                        .lineLimit(4...10)
                        .accessibilityIdentifier("topics-new-message")
                        .focused($focus, equals: .message)
                        .padding(.vertical, DesignTokens.Space.stackMedium)
                        .herdrField(invalid: problem != nil, focused: focus == .message)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            // iPad: a form-width dialog (`Size.dialog`), not a full-width page.
            .frame(maxWidth: DesignTokens.Size.dialog, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Palette.ground.ignoresSafeArea())
            .navigationTitle("New topic")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("topics-new-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(starting ? "Starting…" : "Start") {
                        starting = true
                        problem = nil
                        Task {
                            let failure = await start(trimmedTitle, trimmedMessage)
                            starting = false
                            if let failure { problem = failure } else { dismiss() }
                        }
                    }
                    .disabled(trimmedTitle.isEmpty || trimmedMessage.isEmpty || starting)
                    .accessibilityIdentifier("topics-new-start")
                }
            }
        }
        .tint(Palette.text)
    }

    private enum Field: Hashable { case title, message }
}

/// One topic's composer draft: its text, its files and their uploads. The page's model keeps
/// it, as the Inbox's pane keeps its own, so the Terminal or the background, which unmount
/// the topic's chat, pause the uploads rather than abandon the draft (herdrup#854).
@MainActor
final class TopicDraft: ObservableObject {
    /// The text. While the topic's chat draws, read only by the composer, so a letter doesn't
    /// redraw the conversation (`ComposerDraftText`); the rest publishes to the whole chat.
    let replyText = ComposerDraftText()
    var reply: String {
        get { replyText.text }
        set { replyText.text = newValue }
    }
    @Published var attachments: [ComposerAttachment] = []
    let uploader = ComposerUploader()
    /// A pick, paste or drop is being staged: attaching and Send wait for it, also in a chat
    /// mounted after the one that started it, so its files join this draft within the cap
    /// and before a send takes the batch (herdrup#862).
    @Published var loadingAttachment = false
    /// A send of this draft is running: Send and chip removal wait for it to settle, also in
    /// a chat mounted after the one that started it (the Inbox keeps its `sending` beside its
    /// draft the same way).
    @Published var sending = false
    /// The file being posted, and the one whose post failed, for the chips.
    @Published var sendingAttachmentID: UUID?
    @Published var failedAttachmentID: UUID?

    /// Where the uploader records a landed upload's host id. Weak: the uploader keeps this
    /// for as long as the file is staged, and a strong draft would keep the uploader alive
    /// with it, so leaving the page would never cancel or discard the uploads (herdrup#861).
    var recordUpload: ComposerUploader.Uploaded {
        { [weak self] id, uploadID in
            guard let self, let index = self.attachments.firstIndex(where: { $0.id == id }) else { return }
            self.attachments[index].uploadID = uploadID
        }
    }
}

// MARK: - A topic's chat

/// One topic's conversation: `agent.transcript` with `topic`, and a composer that sends to
/// this topic only (`agent.topics.send`).
private struct TopicChat: View {
    let client: HerdrClient
    @ObservedObject var model: TopicsModel
    let chat: ChatModel
    let topic: AgentTopic
    let viewer: ChatViewer
    let eventsPaneID: String?
    let isActive: Bool
    let live: Bool
    var isHardwareCovered: Bool = false
    /// iPhone: the topic is its own screen, with "‹ Topics" back to the list.
    let showsBack: Bool
    /// iPad: "‹ Inbox" in the header opens the agent's own conversation (the Chat view).
    let onOpenInbox: () -> Void
    /// iPad, column folded: "Topics ⌥⌘T" at the header's left brings the column back.
    let onShowColumn: (() -> Void)?
    let onOpenTerminal: () -> Void
    let onOpenVoiceSettings: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(ChatPreference.showDetailsKey) private var showDetails = ChatPreference.defaultShowDetails
    @AppStorage(ChatPreference.foldAgentMessagesKey) private var foldAgentMessages = ChatPreference.defaultFoldAgentMessages
    @StateObject private var keyboard = ComposerKeyboard()
    /// The topic's draft, kept by the page's model (`TopicsModel.draft(for:)`).
    @ObservedObject var draft: TopicDraft
    @State private var focused = false
    @State private var dictating = false
    @State private var sendPresses = 0
    @State private var actionNote: String?
    @State private var showAttachSheet = false
    #if DEBUG
    /// The `callsProbe` labels.
    @State private var sendCallsProbe = ""
    @State private var gramPostsProbe = ""
    #endif
    @State private var dropTargeted = false
    /// The chat's whole height, its header's and the send note's: the composer's editor
    /// room is measured from these, never from the composer itself (`composerEditorRoom`).
    @State private var pageHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var noteHeight: CGFloat = 0

    /// The composer's insets around its card, shared by the composer, the Listen player swap,
    /// and the editor-room calculation.
    private static let composerInsets = EdgeInsets(
        top: 4,
        leading: DesignTokens.Space.stackLarge,
        bottom: DesignTokens.Space.stackMedium,
        trailing: DesignTokens.Space.stackLarge
    )
    /// The composer's vertical padding around its card.
    private static var composerPadding: CGFloat { composerInsets.top + composerInsets.bottom }
    /// Kept above the open editor, as Gram's feed cushion.
    private static let roomCushion: CGFloat = 12
    /// How far the composer's pull-to-expand editor may grow over the conversation, as in
    /// the Inbox and Gram: the chat below the header, less the send note, the resting
    /// composer and a cushion.
    private var composerRoom: CGFloat {
        max(0, pageHeight - headerHeight - noteHeight - Self.composerPadding
            - ComposerStyle.restingHeight - Self.roomCushion)
    }

    private var closed: Bool { topic.state == .closed }
    private var canCompose: Bool { live && !closed }
    private var canAttach: Bool { canCompose && !draft.sending && !draft.loadingAttachment }
    private var hasContent: Bool {
        !draft.attachments.isEmpty || !draft.reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var author: TranscriptAuthor {
        if case .guest(let name, _) = viewer { return .guest(name: name) }
        return .owner
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            // The server lists topics but cannot page a topic's conversation (no
            // `agent_transcript_topic`): say so, and offer no composer that could not show what
            // it sent (herdrup#766). Decided by the capability, which does not change, not by the
            // chat's latest answer: a `transcript_unsupported` while the agent or its session
            // starts is passing, and the mounted chat keeps following and recovers (#775).
            if model.topicTranscripts == false {
                unavailable
            } else {
                // The topic's own state says it works, as the agent's status does for the
                // Inbox; otherwise the page's `working` decides, as in the Inbox.
                ChatView(client: client, model: chat, viewer: viewer, eventsPaneID: eventsPaneID,
                         isActive: isActive, live: live, agentStatus: topic.state.isWorking ? "working" : nil,
                         agentKind: "omp",
                         ground: Palette.groundMachine, onOpenTerminal: onOpenTerminal)
                    .equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                // This topic's own note only: a late receipt for another topic stays with that one.
                if let note = actionNote ?? model.sendNote(for: topic.id) {
                    Text(note).font(Typography.app(12)).foregroundStyle(Palette.textDim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.vertical, 4)
                        .accessibilityIdentifier("topic-send-note")
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { noteHeight = $0 }
                        .onDisappear { noteHeight = 0 }
                }
                ComposerDraftScope {
                    ChatListenComposerSwap(
                        enabled: isActive,
                        cardInsets: Self.composerInsets,
                        onShow: { focused = false },
                        onOpenVoiceSettings: onOpenVoiceSettings
                    ) {
                        composer
                            .environment(\.composerEditorRoom, composerRoom)
                            .padding(Self.composerInsets)
                    }
                }
                .conversationColumn()
            }
        }
        .countsPageRenders()
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        .background(Palette.groundMachine)
        .overlay(alignment: .topLeading) { callsProbe }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("topic-chat")
        .chatSheets(client: client, model: chat, viewer: viewer, presents: isActive, onOpenTerminal: onOpenTerminal)
    }

    /// For the UI tests (DEBUG, topics mock): what the mocks received, as LABELS (GramView's
    /// probes' pattern): `topic-send-calls`, each message an `agent.topics.send` delivered,
    /// joined by "\n---\n"; `topic-gram-posts`, the `gram.post` calls
    /// (`MockTransport.gramPostLogSummary`). "none" before the first. Polled while it shows.
    @ViewBuilder
    private var callsProbe: some View {
        #if DEBUG
        if TopicsMock.enabled {
            ZStack {
                Color.clear
                    .accessibilityElement()
                    .accessibilityIdentifier("topic-send-calls")
                    .accessibilityLabel(sendCallsProbe.isEmpty ? "none" : sendCallsProbe)
                Color.clear
                    .accessibilityElement()
                    .accessibilityIdentifier("topic-gram-posts")
                    .accessibilityLabel(gramPostsProbe.isEmpty ? "none" : gramPostsProbe)
            }
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .task {
                while !Task.isCancelled {
                    sendCallsProbe = TopicsMock.sentMessages.joined(separator: "\n---\n")
                    gramPostsProbe = MockTransport.gramPostLogSummary
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
        #endif
    }

    private var unavailable: some View {
        VStack(spacing: 8) {
            Text("This server can't show topic conversations")
                .font(Typography.app(15, .semibold)).foregroundStyle(Palette.text)
                .accessibilityIdentifier("topic-chat-unavailable")
            Text("Update herdr on this machine to read and send to topics here. The Terminal still shows the agent.")
                .font(Typography.app(13)).foregroundStyle(Palette.textDim)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String { topic.title.isEmpty ? "Untitled topic" : topic.title }

    @ViewBuilder
    private var header: some View {
        if showsBack { phoneHeader } else { padHeader }
    }

    /// iPad: [Topics ⌥⌘T |] ‹ Inbox | Title · status … ⋯, one 48 pt row (owner picks 2026-11-24,
    /// item 14, Apple clean with Before's buttons): ‹ Inbox a compact capsule, the 16 pt title,
    /// ••• a circle.
    private var padHeader: some View {
        HStack(spacing: 12) {
            if let onShowColumn {
                TopicsColumnShowButton(action: onShowColumn)
                TopicsHeaderRule()
            }
            Button(action: onOpenInbox) {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                    Text("Inbox")
                }
            }
            .buttonStyle(.capsule(.secondary, .compact))
            .accessibilityLabel("Inbox")
            .accessibilityIdentifier("topic-inbox-link")
            TopicsHeaderRule()
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title)
                    .font(Typography.app(16, .semibold)).foregroundStyle(Palette.text).lineLimit(1)
                    .accessibilityIdentifier("topic-chat-title")
                TopicStatusText(topic: topic, size: 13)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            actionsMenu
        }
        .frame(height: 48)
        .padding(.leading, 16).padding(.trailing, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
    }

    /// iPhone: ‹ Topics … Terminal ⋯, then the title large, and "• Working · herdr-app" under
    /// it. ‹ Topics and Terminal are compact capsules and ••• a circle (item 14); the title
    /// keeps the large-title scale. The topic is full screen here, without the page's
    /// Topics | Chat | Terminal switch, so Terminal opens the agent's pane from the topic: a
    /// topic runs inside the agent's one omp, with no terminal of its own.
    private var phoneHeader: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    focused = false
                    model.selectedTopicID = nil
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                        Text("Topics")
                    }
                }
                .buttonStyle(.capsule(.secondary, .compact))
                .accessibilityLabel("Topics")
                .accessibilityIdentifier("topic-back")
                Spacer(minLength: 8)
                Button {
                    focused = false
                    onOpenTerminal()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "terminal").font(.system(size: 11, weight: .semibold))
                        Text("Terminal")
                    }
                }
                .buttonStyle(.capsule(.secondary, .compact))
                .accessibilityLabel("Terminal")
                .accessibilityIdentifier("topic-terminal")
                .padding(.trailing, 8)
                actionsMenu
            }
            .frame(height: 50)
            .padding(.leading, 16).padding(.trailing, 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Typography.app(22, .bold)).foregroundStyle(Palette.text).lineLimit(2)
                    .accessibilityIdentifier("topic-chat-title")
                HStack(spacing: 0) {
                    TopicStatusText(topic: topic, size: 13)
                    if !model.agentName.isEmpty {
                        if TopicStatusText.text(for: topic) != nil {
                            TopicsSeparator(size: 13)
                        }
                        Text(model.agentName).font(Typography.app(13)).foregroundStyle(Palette.textDim).lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20).padding(.bottom, 10)
        }
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.hairlineQuiet).frame(height: 1) }
    }

    /// ⋯: Show/Hide details and Close or Reopen.
    private var actionsMenu: some View {
        Menu {
            Button {
                showDetails.toggle()
            } label: {
                Label(showDetails ? "Hide details" : "Show details",
                      systemImage: showDetails ? "text.line.first.and.arrowtriangle.forward" : "list.bullet")
            }
            .accessibilityIdentifier("chat-toggle-details")
            Button {
                foldAgentMessages.toggle()
            } label: {
                Label(foldAgentMessages ? "Show agent messages in full" : "Fold agent messages",
                      systemImage: foldAgentMessages ? "bubble.left.and.bubble.right" : "text.bubble")
            }
            .accessibilityIdentifier("chat-toggle-fold-agent-messages")
            if closed {
                Button {
                    Task { actionNote = await model.reopen(client: client, topicID: topic.id) }
                } label: { Label("Reopen", systemImage: "arrow.uturn.backward") }
            } else {
                Button {
                    Task { actionNote = await model.close(client: client, topicID: topic.id) }
                } label: { Label("Close", systemImage: "archivebox") }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(.circle())
        .accessibilityLabel("Topic actions")
        .help("Topic actions")
        .accessibilityIdentifier("topic-actions")
    }

    /// The Inbox's composer, piece for piece: the paperclip's sheet and pickers, pasted and
    /// dropped files, the chip strip with each file uploading as it is added, the mic,
    /// Saved Prompts in Send's slot while the draft is empty, and the pull-to-expand editor.
    private var composer: some View {
        AdaptiveComposer(
            text: draft.reply,
            isFocused: focused,
            hasAccessory: !draft.attachments.isEmpty || draft.loadingAttachment,
            showsLeading: keyboard.isVisible && focused,
            isRecording: dictating
        ) { editorHeight in
            ComposerTextField(
                text: Bindable(draft.replyText).text,
                isEnabled: canCompose && !dictating,
                isFocused: focused,
                onFocusChange: { focused = $0 },
                placeholder: "",
                accessibilityIdentifier: "topic-composer-input",
                capitalization: .sentences,
                autocorrection: .default,
                onChange: { _, _ in actionNote = nil },
                onCommandReturn: { send() },
                onPasteFile: { stageFiles([$0]) },
                fixedHeight: editorHeight
            )
            .frame(minWidth: 0, maxWidth: .infinity)
            .overlay(alignment: .leading) {
                if draft.reply.isEmpty && !dictating {
                    Text(closed ? "Closed. Reopen it to continue." : "Message \(topic.title.isEmpty ? "this topic" : topic.title)")
                        .font(Typography.app(16)).foregroundStyle(Palette.textDim)
                        .lineLimit(1).allowsHitTesting(false)
                }
            }
        } accessory: {
            attachmentStrip
        } leading: {
            Button { focused = false } label: {
                ComposerActionIcon(image: Image("ComposerKeyboard"))
            }
            .buttonStyle(ComposerIconButtonStyle())
            .accessibilityLabel("Collapse keyboard")
        } actions: {
            HStack(spacing: 4) {
                ComposerAttachButton(busy: draft.loadingAttachment) { openAttachSheet() }
                    .disabled(!canAttach)
                    .accessibilityIdentifier("topic-attach-button")
                MicButton(
                    text: Bindable(draft.replyText).text,
                    isActive: isActive,
                    isHardwareCovered: isHardwareCovered || showAttachSheet,
                    recording: $dictating,
                    context: VoiceContext(
                        activeAgent: model.agentName.isEmpty ? nil : model.agentName,
                        topicTitle: topic.title
                    ),
                    onVoiceSubmit: { _ in send() },
                    // A guest's topic speech is never a command for the owner's agents.
                    voicePolicy: viewer.isGuest ? .guest : .owner
                )
                    .fixedSize()
                    .disabled(!canCompose || draft.sending)
                // One slot for Send and Saved Prompts, so the Send press survives the swap
                // the clearing composer makes in the same frame.
                ZStack {
                    if hasContent {
                        Button { send() } label: {
                            ComposerActionIcon(image: Image("ComposerSend"), primary: true, busy: draft.sending,
                                               progress: draft.uploader.sendProgress(draft.attachments,
                                                                                     sending: draft.sending))
                        }
                        .buttonStyle(ComposerIconButtonStyle())
                        .disabled(!canCompose || draft.sending || dictating || draft.loadingAttachment)
                        .fixedSize()
                        .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                        .accessibilityLabel("Send to topic")
                        .accessibilityIdentifier("topic-send-button")
                    } else {
                        // A saved prompt fills the composer and goes to this topic, like a typed one.
                        SavedPromptsMenu { prompt in
                            draft.reply = prompt.text
                            send()
                        }
                        .disabled(!canCompose || draft.sending || dictating || draft.loadingAttachment)
                        .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                        .accessibilityIdentifier("topic-saved-prompts")
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: hasContent)
                .modifier(ChatSendPress(trigger: sendPresses))
            }
            .buttonStyle(.plain)
        }
        .opacity(canCompose ? 1 : 0.45)
        .disabled(!canCompose)
        // A file dragged from Files or a Mac lands like a paste, anywhere on the bar.
        .onDrop(of: [.item], isTargeted: $dropTargeted) { stageFiles($0) }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: ComposerStyle.cornerRadius, style: .continuous)
                    .strokeBorder(Palette.brand, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .composerAttachPicker(
            isPresented: $showAttachSheet, loading: $draft.loadingAttachment,
            room: { ComposerStaging.maxAttachments - draft.attachments.count }
        ) { outcome in addPicked(outcome) }
        // Leaving the topic, for the list, the Terminal or the background, stops its uploads
        // (a send waiting on one keeps it) and keeps them: coming back resumes them. The
        // page's end releases the uploader, which cancels and discards them.
        .onDisappear { draft.uploader.pause() }
        .onAppear { draft.uploader.resume() }
    }

    @ViewBuilder
    private var attachmentStrip: some View {
        if !draft.attachments.isEmpty || draft.loadingAttachment {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(draft.attachments) {
                        attachmentChip($0)
                            .transition(AppMotion.chipTransition(reduceMotion: reduceMotion))
                    }
                    if draft.loadingAttachment {
                        HStack(spacing: 8) {
                            Spinner(diameter: 12, lineWidth: 1.5)
                            Text("Adding attachment…").font(Typography.app(12))
                        }
                        .foregroundStyle(Palette.textDim)
                        .padding(12)
                        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: 15))
                        .transition(AppMotion.chipTransition(reduceMotion: reduceMotion))
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: draft.attachments.map(\.id))
                .animation(AppMotion.fade(reduceMotion: reduceMotion), value: draft.loadingAttachment)
                .padding(.horizontal, 7)
            }
            .fixedSize(horizontal: false, vertical: true)
            .transition(AppMotion.opacityTransition)
        }
    }

    private func attachmentChip(_ file: ComposerAttachment) -> some View {
        let state = ComposerAttachmentState.for(
            file, upload: draft.uploader.phase(of: file.id), sending: draft.sending,
            sendingID: draft.sendingAttachmentID, failedID: draft.failedAttachmentID)
        // A file still uploading can go: removing it cancels its upload. Only a send in
        // flight holds the strip, so the batch it is delivering stays whole.
        return ComposerAttachmentChip(
            name: file.name, size: file.size, isImage: file.isImage,
            previewURL: file.staged?.url, state: state,
            canRemove: !draft.sending,
            onRemove: { removeAttachment(file) },
            onRetry: { draft.uploader.retry(file.id) }
        )
        .accessibilityIdentifier("topic-attachment")
    }

    /// Files go to the agent as Grams addressed to it by name, the name its topics list
    /// carries; nil until the first list answers.
    private var attachTarget: String? { model.agentName.isEmpty ? nil : model.agentName }

    private func takesAttachment() -> Bool {
        guard draft.attachments.count < ComposerStaging.maxAttachments else {
            actionNote = "Up to \(ComposerStaging.maxAttachments) attachments at a time."
            return false
        }
        guard attachTarget != nil else {
            actionNote = "Files can be attached once the agent's topics have loaded."
            return false
        }
        return true
    }

    private func openAttachSheet() {
        guard canAttach, takesAttachment() else { return }
        showAttachSheet = true
    }

    /// Stages pasted or dropped files by the composer's paste and drop rule (`PastedFile`)
    /// within the attachment cap, then adds them exactly as a paperclip pick. False when
    /// none is a file this composer takes, so a paste falls back to text.
    private func stageFiles(_ providers: [NSItemProvider]) -> Bool {
        let files = TerminalFileDrop.files(in: providers)
        guard canAttach, !files.isEmpty, takesAttachment() else { return false }
        let room = ComposerStaging.maxAttachments - draft.attachments.count
        let staging = PastedFile.stageAll(files, room: room)
        draft.loadingAttachment = true
        Task { @MainActor in
            let outcome = await staging()
            draft.loadingAttachment = false
            addPicked(outcome)
        }
        return true
    }

    /// Staged picks, pastes or drops join the draft and start uploading at once, so Send
    /// only has to post them and send the message.
    private func addPicked(_ outcome: ComposerPickOutcome) {
        let picked = outcome.files.map {
            ComposerAttachment(name: $0.name, mime: $0.mime, isImage: $0.isImage, staged: $0.staged)
        }
        draft.attachments += picked
        draft.uploader.start(picked, client: client, uploaded: draft.recordUpload)
        actionNote = outcome.note
    }

    private func removeAttachment(_ file: ComposerAttachment) {
        guard let current = draft.attachments.first(where: { $0.id == file.id }) else { return }
        draft.attachments.removeAll { $0.id == file.id }
        // Cancels a running upload, deletes the staged bytes, and discards a finished upload.
        draft.uploader.remove(current)
        // A file dropped after its Gram posted (a batch that failed halfway) must not stay
        // behind in the agent's Gram inbox.
        if let messageID = current.messageID, !viewer.isGuest {
            Task { try? await client.gramDelete(id: messageID) }
        }
    }

    private func send() {
        guard canCompose, !draft.sending, !dictating, !draft.loadingAttachment, hasContent else { return }
        let text = draft.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let batch = draft.attachments
        // The bubble enters (and the chat follows it) on the send motion; staged now.
        guard let id = withAnimation(ChatSendMotion.bubble(reduceMotion: reduceMotion), {
            model.stage(topicID: topic.id, text: text, author: author, files: batch)
        }) else { return }
        draft.sending = true
        actionNote = nil
        if ChatSendMotion.acceptSend(reduceMotion: reduceMotion) { sendPresses += 1 }
        let clearedReply = draft.reply
        ChatSendMotion.clearComposer(inChat: true) { draft.reply = "" }
        // The send runs on in the draft's state: leaving the topic (the Terminal, the
        // background) does not end it, and a chat mounted meanwhile shows it running, Send and
        // chip removal held, until it settles.
        Task { () async -> Void in
            defer { draft.sending = false; draft.sendingAttachmentID = nil }
            draft.failedAttachmentID = nil
            // The Inbox's way: each file posts as a Gram to the agent, then one message names
            // them all with how to fetch them (`GramAttachmentPrompt`). The topic runs in the
            // agent's own omp, so `herdr gram get-file` finds them there too.
            guard !batch.isEmpty else {
                await model.send(client: client, topicID: topic.id, outgoingID: id, text: text)
                return
            }
            // The least the message can go out as: the files' references with the ids already
            // known, the rest left empty, so no Gram is posted for a message that cannot fit.
            let shortest = GramAttachmentPrompt.text(text, delivered: batch.map {
                GramAttachmentPrompt.Delivered(name: $0.name, isImage: $0.isImage, messageID: $0.messageID ?? "")
            })
            let reached = await model.send(client: client, topicID: topic.id, outgoingID: id, text: text,
                                           shortest: shortest) {
                guard let delivered = await postAttachments(batch) else { return nil }
                return GramAttachmentPrompt.text(text, delivered: delivered)
            }
            if reached {
                // Each file's staged bytes went when its Gram posted: nothing left to discard.
                let sentIDs = Set(batch.map(\.id))
                draft.attachments.removeAll { sentIDs.contains($0.id) }
                draft.uploader.forget(sentIDs)
            } else if draft.reply.isEmpty {
                // Not delivered: the chips (their Grams remembered) and the text stay for a retry.
                draft.reply = clearedReply
            }
        }
    }

    /// Posts each file as a Gram to the agent (`GramAttachmentSender`), remembering each
    /// step so a retry resumes rather than re-sends; nil when one failed.
    private func postAttachments(_ batch: [ComposerAttachment]) async -> [GramAttachmentPrompt.Delivered]? {
        guard let target = attachTarget else {
            actionNote = "Files can be attached once the agent's topics have loaded."
            return nil
        }
        let guestName: String? = { if case .guest(let name, _) = viewer { return name } else { return nil } }()
        let topicTitle = title
        let sender = draft.uploader.sender(client: client, uploaded: draft.recordUpload, post: { [client] _, attachment in
            if let guestName {
                return try await client.guestGramPost(
                    text: "Attachment from \(guestName) for the topic \(topicTitle).", to: target,
                    attachment: attachment
                ).id
            }
            return try await client.gramPost(
                text: "Attachment for the topic \(topicTitle).", to: target, attachment: attachment
            ).id
        })
        let result = await sender.send(batch, sending: { draft.sendingAttachmentID = $0.id }) { file in
            guard let index = draft.attachments.firstIndex(where: { $0.id == file.id }) else { return }
            draft.attachments[index] = file
        }
        switch result {
        case .success(let delivered):
            return delivered
        case .failure(let failure):
            draft.failedAttachmentID = failure.attachment.id
            actionNote = failure.note("Send failed: \(failure.error)")
            return nil
        }
    }
}
