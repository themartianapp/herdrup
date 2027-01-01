import Foundation

// The Chat view's model of an omp conversation: the entries loaded so far (newest page,
// older pages scrolled in, live `after` refreshes merged by id) and the turns the view
// draws from them.

// MARK: - Turns

/// One step line inside a work group.
public struct TranscriptStepRow: Identifiable, Sendable, Equatable {
    public let id: String
    /// omp's tool name (`read`, `search`, `edit`, `bash`), drawn before the intent.
    public let tool: String
    public let intent: String
    public let status: TranscriptStepStatus
    public let detail: String?
    public let tsMs: UInt64
    public let messagesSent: [TranscriptSentMessage]

    public init(
        id: String,
        tool: String,
        intent: String,
        status: TranscriptStepStatus,
        detail: String? = nil,
        tsMs: UInt64 = 0,
        messagesSent: [TranscriptSentMessage] = []
    ) {
        self.id = id
        self.tool = tool
        self.intent = intent
        self.status = status
        self.detail = detail
        self.tsMs = tsMs
        self.messagesSent = messagesSent
    }
}

/// A run of thinking and tool steps between two things worth showing (a reply, a note, a
/// question): one "Thought" line and one "Worked for … · N steps" line in the chat.
public struct TranscriptWork: Identifiable, Sendable, Equatable {
    /// The first entry's id, unless the group was already drawn under a later entry's id (an
    /// older page merged in front of it): then that one, so the chat's row id holds.
    public internal(set) var id: String
    /// Non-empty thoughts, oldest first. The collapsed line shows the newest.
    public internal(set) var thoughts: [String]
    public internal(set) var steps: [TranscriptStepRow]
    public let startMs: UInt64
    /// When the work ended: the next entry's time, else the group's own last entry.
    public internal(set) var endMs: UInt64
    /// omp is still in this run (the newest group while the agent works).
    public internal(set) var live: Bool

    public var latestThought: String? { thoughts.last }
}

public enum TranscriptItem: Identifiable, Sendable, Equatable {
    case work(TranscriptWork)
    case reply(id: String, text: String, final: Bool)
    case note(id: String, tsMs: UInt64, TranscriptNote)
    case job(JobTimelineRow)
    case team(HelperTeamRow)
    case plan(id: String, [TranscriptPlanItem])
    /// `pending` is set while this is the agent's open question (`pending_ask`).
    case ask(id: String, TranscriptAsk, pending: TranscriptPendingAsk?)
    /// Only failed or interrupted turns are kept; a normal end draws nothing.
    case turnFailed(id: String, status: TranscriptTurnEndStatus, error: String?)
    case summary(id: String, text: String, tokensBefore: UInt64? = nil, tokensAfter: UInt64? = nil)
    /// A topic the agent suggests (open), or one taken up or set aside (drawn compactly).
    case topicSuggestion(id: String, TranscriptTopicSuggestion)
    /// A message the Inbox handed to a topic, or a topic to the Inbox: it opens a turn.
    case relay(id: String, TranscriptRelay)

    public var id: String {
        switch self {
        case .work(let work): return work.id
        case .job(let job): return job.id
        case .team(let team): return team.id
        case .reply(let id, _, _), .note(let id, _, _), .plan(let id, _), .ask(let id, _, _),
             .turnFailed(let id, _, _), .summary(let id, _, _, _), .topicSuggestion(let id, _), .relay(let id, _):
            return id
        }
    }

    /// Whether a chat ask item should offer the "Open question" sheet button.
    /// Form asks use their inline stepper instead, and settled or no-longer-pending
    /// questions are already finished.
    public var showsOpenQuestionAction: Bool {
        guard case .ask(_, let ask, let pending) = self else { return false }
        if let form = ask.form ?? pending?.form, !form.fields.isEmpty { return false }
        return !ask.isSettled && pending != nil
    }
}

/// A user prompt and everything omp did about it. The first turn of a page may have no
/// prompt (the page began at a compaction summary, or the branch start).
public struct TranscriptTurn: Identifiable, Sendable, Equatable {
    public let id: String
    public let prompt: TranscriptEntry?
    public internal(set) var items: [TranscriptItem]
    public let startMs: UInt64
    public let attachmentPrompt: GramAttachmentPrompt.Parsed?

    init(id: String, prompt: TranscriptEntry?, items: [TranscriptItem], startMs: UInt64) {
        self.id = id
        self.prompt = prompt
        self.items = items
        self.startMs = startMs
        if case .user(let text, _, _)? = prompt?.kind {
            attachmentPrompt = GramAttachmentPrompt.parse(text)
        } else {
            attachmentPrompt = nil
        }
    }

    public var promptText: String? {
        if case .user(let text, _, _)? = prompt?.kind { return text }
        return nil
    }

    public var promptAuthor: TranscriptAuthor? {
        if case .user(_, let author, _)? = prompt?.kind { return author }
        return nil
    }

    public var promptOrigin: TranscriptOrigin? {
        if case .user(_, _, let origin)? = prompt?.kind { return origin }
        return nil
    }
}

public enum TranscriptGrouping {
    /// Groups entries (oldest first) into turns. A turn starts at each `user` entry; inside
    /// it, consecutive thinking and steps fold into one work group, while replies (including
    /// mid-task ones), notes, plans, questions and failures stand on their own in order.
    /// Only the newest plan of a turn is kept, where it arrived.
    /// `keepWorkIDs` are the ids the work groups on screen are drawn under now. A group that now
    /// starts earlier (an older page, capped mid-group, merged in front of it) keeps the first of
    /// them it contains, so the chat's scroll anchor and open disclosures stay on the same row.
    public static func turns(
        _ entries: [TranscriptEntry],
        pendingAsk: TranscriptPendingAsk? = nil,
        working: Bool = false,
        keepWorkIDs: Set<String> = [],
        jobStartCache: JobTimelineStartCache = JobTimelineStartCache()
    ) -> [TranscriptTurn] {
        let jobResult = JobTimeline.timelines(entries: entries, working: working, startCache: jobStartCache)
        var turns: [TranscriptTurn] = []
        var current: TranscriptTurn?
        var openWork: TranscriptWork?
        var pendingSeen = false
        // Helpers' messages share the newest card until the chat says something else, as a
        // job's reports share a timeline.
        var teamOpen = false

        func closeWork(at endMs: UInt64?) {
            guard var work = openWork else { return }
            if let endMs { work.endMs = max(work.endMs, endMs) }
            current?.items.append(.work(work))
            openWork = nil
        }
        func append(_ item: TranscriptItem, _ entry: TranscriptEntry) {
            closeWork(at: entry.tsMs)
            if current == nil {
                current = TranscriptTurn(id: entry.id, prompt: nil, items: [], startMs: entry.tsMs)
            }
            current?.items.append(item)
        }

        for entry in jobResult.entries {
            if JobTimeline.endsOpenTimelines(entry) { teamOpen = false }
            switch entry.kind {
            case .user:
                closeWork(at: entry.tsMs)
                if let turn = current { turns.append(turn) }
                current = TranscriptTurn(id: entry.id, prompt: entry, items: [], startMs: entry.tsMs)
            case .thinking, .step:
                if current == nil {
                    current = TranscriptTurn(id: entry.id, prompt: nil, items: [], startMs: entry.tsMs)
                }
                var work = openWork ?? TranscriptWork(id: entry.id, thoughts: [], steps: [], startMs: entry.tsMs,
                                                      endMs: entry.tsMs, live: false)
                if keepWorkIDs.contains(entry.id), !keepWorkIDs.contains(work.id) { work.id = entry.id }
                work.endMs = max(work.endMs, entry.tsMs)
                if case .thinking(let text) = entry.kind {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { work.thoughts.append(trimmed) }
                } else if case .step(let step) = entry.kind {
                    work.steps.append(TranscriptStepRow(id: entry.id, tool: step.tool, intent: step.intent,
                                                        status: step.status, detail: step.detail,
                                                        tsMs: entry.tsMs, messagesSent: step.messagesSent))
                }
                openWork = work
            case .reply(let text, let final):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                append(.reply(id: entry.id, text: text, final: final), entry)
            case .note(let note):
                if let jobs = jobResult.rows[entry.id] {
                    for job in jobs { append(.job(job), entry) }
                } else if let (from, text) = HelperTeam.message(note) {
                    let message = HelperMessage(id: entry.id, tsMs: entry.tsMs, text: text)
                    if teamOpen, let place = current?.items.lastIndex(where: { if case .team = $0 { return true }; return false }),
                       case .team(var team)? = current?.items[place] {
                        team.add(message, from: from)
                        current?.items[place] = .team(team)
                    } else {
                        append(.team(HelperTeamRow(id: entry.id, helpers: [HelperTeamMember(name: from, messages: [message])])), entry)
                        teamOpen = true
                    }
                } else {
                    append(.note(id: entry.id, tsMs: entry.tsMs, note), entry)
                }
            case .plan(let items):
                current?.items.removeAll { if case .plan = $0 { return true }; return false }
                append(.plan(id: entry.id, items), entry)
            case .ask(let ask):
                // One card per question: its own entry, answered or open. An answer in the
                // entry wins over a `pending_ask` that has not caught up with it yet.
                if pendingAsk?.id == entry.id { pendingSeen = true }
                let pending = !ask.isSettled && pendingAsk?.id == entry.id ? pendingAsk : nil
                append(.ask(id: entry.id, ask, pending: pending), entry)
            case .turnEnd(let status, let error):
                if status == .done {
                    closeWork(at: entry.tsMs)
                } else {
                    append(.turnFailed(id: entry.id, status: status, error: error), entry)
                }
            case .summary(let text, let tokensBefore, let tokensAfter):
                closeWork(at: entry.tsMs)
                // A compaction summary opens a prompt-less turn of its own, so whatever omp
                // did after it is not drawn under the prompt from before it.
                if let turn = current { turns.append(turn) }
                current = TranscriptTurn(
                    id: entry.id,
                    prompt: nil,
                    items: [.summary(id: entry.id, text: text, tokensBefore: tokensBefore, tokensAfter: tokensAfter)],
                    startMs: entry.tsMs
                )
            case .topicSuggestion(let suggestion):
                // A state this app does not know draws nothing.
                guard suggestion.state != .unknown else { continue }
                append(.topicSuggestion(id: entry.id, suggestion), entry)
            case .relay(let relay):
                // A handed-over message starts the agent's turn as a prompt does, but it is
                // not the reader's: a prompt-less turn that opens with it.
                closeWork(at: entry.tsMs)
                if let turn = current { turns.append(turn) }
                current = TranscriptTurn(id: entry.id, prompt: nil, items: [.relay(id: entry.id, relay)],
                                         startMs: entry.tsMs)
            case .unknown:
                continue
            }
        }
        if working, openWork != nil { openWork?.live = true }
        closeWork(at: nil)
        if let turn = current { turns.append(turn) }

        // The open question belongs at the end of the conversation even if its own entry is
        // not loaded (it always is on the newest page, but a server may trim differently).
        if let pendingAsk, !pendingSeen {
            let item = TranscriptItem.ask(id: pendingAsk.id,
                                          TranscriptAsk(questions: pendingAsk.questions, answer: nil,
                                                        form: pendingAsk.form),
                                          pending: pendingAsk)
            if turns.isEmpty {
                turns.append(TranscriptTurn(id: pendingAsk.id, prompt: nil, items: [item], startMs: 0))
            } else {
                turns[turns.count - 1].items.append(item)
            }
        }
        return turns
    }
}

// MARK: - Store

/// The conversation the Chat view shows, and the calls that change it: the newest page,
/// older pages as the reader scrolls up, and live refreshes of what omp appended.
///
/// Entries are kept oldest first and de-duplicated by id. A live (`after`) refresh may
/// re-send an entry that changed (a step that finished, a question that got its answer);
/// it replaces the copy in place.
@MainActor
public final class TranscriptStore {
    /// Turns per older page (the server clamps to 1...50). Nonisolated: it is the init's
    /// default argument, which the caller evaluates in its own context.
    public nonisolated static let pageTurns: UInt32 = 20
    /// Turns on the first (newest) page. A turn is everything from one prompt to the next,
    /// so on a long agent session 20 turns ran to ~1700 entries (~760 KB) before the chat
    /// could draw; the reader scrolls up for more, a `pageTurns` page at a time.
    public nonisolated static let newestPageTurns: UInt32 = 5
    /// Bytes on the first page, from a server that honours `max_bytes`. Five turns of a
    /// long-running agent still came to 600 KB+ (1,400 entries), all fetched over SSH before
    /// the chat drew; 64 KB is ~200 entries, and the older rest loads on scroll.
    public nonisolated static let newestPageBytes: UInt32 = 65_536
    /// Bytes on an older page (20 turns reached 1.2 MB).
    public nonisolated static let olderPageBytes: UInt32 = 262_144

    public let target: String
    /// The subagent whose own conversation this store pages (read-only), or nil for the
    /// agent's.
    public let subagent: String?
    /// The gitmoot review (run id) whose conversation this store pages (read-only), or nil.
    public let review: String?
    /// The topic whose conversation this store pages (`agent.transcript` with `topic`), or nil
    /// for the agent's own one (the Inbox). One store per (agent, topic).
    public let topic: String?
    /// The agent's own name as reported on the transcript page.
    public private(set) var agentName: String?
    public private(set) var entries: [TranscriptEntry] = []
    public private(set) var turns: [TranscriptTurn] = []
    /// The ids the work groups of `turns` are drawn under, for `TranscriptGrouping.turns(keepWorkIDs:)`.
    /// Only the rows drawn just before a regroup: an id a newer snapshot replaced (a kept page's
    /// `work-1` under a live page that starts at `work-69`) is no row's anymore and must not win.
    private var drawnWorkIDs: Set<String> = []
    private let jobStartCache = JobTimelineStartCache()
    public private(set) var pendingAsk: TranscriptPendingAsk?
    public private(set) var working: TranscriptWorking?
    public private(set) var compacting: TranscriptCompacting?
    public private(set) var model: TranscriptModel?
    public private(set) var recap: TranscriptRecap?
    public private(set) var plan: [TranscriptPlanItem]?
    /// Live metadata like `plan`: the newest and every `after` page replace it (absent
    /// clears it); an older page never rolls it back.
    public private(set) var subagents: [TranscriptSubagent] = []
    /// The gitmoot reviews the agent requested: live metadata like `subagents`.
    public private(set) var reviews: [TranscriptReview] = []
    /// CI / check summaries for PRs and workflow runs referenced by the agent (owner only):
    /// live metadata like `subagents` and `reviews`.
    public private(set) var ciChecks: [TranscriptCiCheck] = []

    /// A subagent's or a gitmoot review's conversation: read-only, never the agent's own.
    public var pagesSideConversation: Bool { subagent != nil || review != nil }

    public var currentPlan: [TranscriptPlanItem] {
        if let plan { return plan }
        for entry in entries.reversed() {
            if case .plan(let items) = entry.kind { return items }
        }
        return []
    }
    public private(set) var sessionID: String?
    public private(set) var outbox = TranscriptOutbox()
    /// The server has older turns than the ones loaded.
    public private(set) var hasOlder = false
    /// A page (or a failure) has been applied at least once.
    public private(set) var loaded = false
    /// Why the newest refresh failed; nil after one succeeds.
    public private(set) var lastError: Error?
    public private(set) var loadingOlder = false
    /// A page kept from an earlier launch is on screen and the first refresh has not
    /// answered yet (`showCached`). A loaded page or a failed refresh ends it.
    public private(set) var isShowingCached = false
    /// True once `showCached` has painted a kept disk page (remains true even if a
    /// subsequent refresh fails, because the cached page stays on screen until a live
    /// snapshot replaces it).
    public private(set) var hasCachedPage = false
    public var onChange: (() -> Void)?
    /// Called after every live server transcript page is applied (`applyNewest` or `mergeAfter`),
    /// even when the payload is identical and `onChange` is skipped to avoid redrawing the chat.
    /// Never called for disk-cached pages (`showCached`), older history paging (`mergeOlder`), or
    /// failed/cancelled refreshes.
    public var onLiveRefresh: (() -> Void)?

    private var afterCursor: String?
    private var beforeCursor: String?
    /// Bumped whenever a newest page replaces the list, so a page fetched against the
    /// old list (older or after) is dropped instead of merged into the wrong history.
    private var generation = 0
    private var refreshing = false
    private var refreshAgain = false
    private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    public private(set) var hasSnapshot = false
    /// True after `cursor_expired` invalidates the live cursor baseline until a live newest-page
    /// reload establishes a fresh boundary, so sends staged during the gap never arm `Press Enter`.
    private var recoveryBaselineExpired = false
    /// The snapshot was fetched without `relay` entries: once the client learns the server
    /// offers them (a later request's capability discovery, never a `ping` of its own), the
    /// next refresh reloads the newest page with them, once.
    private var snapshotWithoutRelays = false
    /// Answers sent from this device that the server has not reported yet, so the card
    /// does not flash its buttons back between the tap and the next refresh.
    private var localAnswers: [String: LocalAnswer] = [:]

    private enum LocalAnswer {
        case options([String])
        case form([AskFormAnswer])
        /// Sent, not confirmed (`sent_unconfirmed`): no answer to show as omp's yet.
        case formSent([AskFormAnswer])

        func applied(to ask: TranscriptAsk) -> TranscriptAsk {
            switch self {
            case .options(let options):
                return TranscriptAsk(questions: ask.questions, answer: options, form: ask.form)
            case .form(let answers):
                return TranscriptAsk(questions: ask.questions,
                                     answer: answers.map { "\($0.question): \($0.answer)" },
                                     form: ask.form, formAnswer: answers, formStatus: .answered)
            case .formSent(let answers):
                return TranscriptAsk(questions: ask.questions, form: ask.form, sentFormAnswer: answers)
            }
        }
    }
    private let pageTurns: UInt32
    private let newestPageTurns: UInt32
    /// The clock that ages unmatched sends (`TranscriptOutbox.demoteUnseen`); tests inject one.
    private let now: () -> Date

    public init(target: String, subagent: String? = nil, review: String? = nil, topic: String? = nil,
                pageTurns: UInt32 = TranscriptStore.pageTurns,
                newestPageTurns: UInt32 = TranscriptStore.newestPageTurns,
                now: @escaping () -> Date = { Date() }) {
        self.target = target
        self.subagent = subagent
        self.review = review
        self.topic = topic
        self.pageTurns = pageTurns
        self.newestPageTurns = newestPageTurns
        self.now = now
    }

    public var isWorking: Bool { working != nil }
    public var isCompacting: Bool { compacting != nil }

    /// True when the store has painted a transcript from either the server or the disk cache
    /// (including after a later refresh fails while keeping the cached page on screen).
    public var hasLoadedTranscript: Bool { hasSnapshot || hasCachedPage }

    /// True ONLY when an initial live transcript load actually failed and no live snapshot has
    /// loaded yet. False before the first refresh settles and false while showing a cached page
    /// (`showCached`) whose initial live refresh has not failed.
    public var initialLoadFailed: Bool {
        loaded && !hasSnapshot && !isShowingCached && lastError != nil
    }

    /// True ONLY when `id` was positively matched against a real user entry in the transcript
    /// by `TranscriptOutbox.reconcile`. False when discarded, still pending, failed, or rolled
    /// over into a previous session.
    public func isOutgoingMatched(_ id: String) -> Bool {
        outbox.matchedOutgoingIDs.contains(id)
    }

    /// True ONLY when `id` still points to an active, baselined `.unconfirmed` outbox entry
    /// in the current session. False if matched/consumed, discarded, demoted, rolled over into
    /// a previous session, or `nil`.
    public func canRecoverUnsubmitted(_ id: String?) -> Bool {
        guard let id else { return false }
        return outbox.canRecoverUnsubmitted(id)
    }

    /// Brings the conversation up to date: the newest page on first use (or after the
    /// server forgot the cursor), otherwise only what was appended since. Concurrent calls
    /// coalesce into one more round after the one in flight.
    public func refresh(client: HerdrClient) async {
        if refreshing {
            refreshAgain = true
            await withCheckedContinuation { refreshWaiters.append($0) }
            return
        }
        refreshing = true
        defer {
            refreshing = false
            for waiter in refreshWaiters { waiter.resume() }
            refreshWaiters.removeAll(keepingCapacity: true)
        }
        var appliedLivePage = false
        repeat {
            refreshAgain = false
            if await refreshOnce(client: client) {
                appliedLivePage = true
                // Process each applied live page individually so a coalesced working -> idle
                // pair observes working before idle (#1036), without letting a transient
                // failure in an earlier round demote before a live page arrives (#1039).
                if outbox.demoteUnseen(now: now(), working: isWorking, refreshSucceeded: true) {
                    onChange?()
                }
            }
        } while refreshAgain
        // Never pending forever: if no live page arrived across the batch, run bounded
        // failure-only expiry once after the batch finishes (#1039).
        if !appliedLivePage, outbox.demoteUnseen(now: now(), working: false, refreshSucceeded: false) {
            onChange?()
        }
    }

    @discardableResult
    private func refreshOnce(client: HerdrClient) async -> Bool {
        let relaysLearned = snapshotWithoutRelays ? await client.learnedRelayEntries() : false
        guard let after = afterCursor, !relaysLearned else {
            return await reload(client: client)
        }
        let version = generation
        do {
            // What this store holds, so marks herdr learns late reach scrolled-in history too.
            let heldFrom = hasOlder ? beforeCursor : ""
            let page = try await client.agentTranscript(target: target, after: after, subagent: subagent,
                                                        review: review, heldFrom: heldFrom, topic: topic)
            guard version == generation else { return false }
            if let session = page.sessionID, let known = sessionID, session != known {
                // omp started a new session in this pane: the old cursor's history is not
                // this conversation any more. Mark outbox entries from the earlier session
                // `.previousSession` immediately so even a failed follow-up reload cannot
                // let a delayed receipt arm recovery against the replacement session.
                let outboxBefore = outbox
                outbox.reconcile([], sessionID: session)
                if outbox != outboxBefore { onChange?() }
                return await reload(client: client)
            }
            if !mergeAfter(page) { return await reload(client: client) }
            return true
        } catch AgentTranscriptError.cursorExpired {
            guard version == generation else { return false }
            // `herdr` rejects a session-A cursor with `cursor_expired` once the pane rolls
            // to session B. Discard the expired cursor and invalidate recovery before
            // awaiting `reload` so both already-armed notices and late
            // `agent_prompt_unsubmitted` receipts stay disarmed if `reload` fails, and
            // subsequent polls keep requesting a fresh newest page until a live baseline
            // is installed.
            afterCursor = nil
            recoveryBaselineExpired = true
            let outboxBefore = outbox
            outbox.invalidateRecoveryBaselines()
            if outbox != outboxBefore { onChange?() }
            return await reload(client: client)
        } catch is CancellationError {
            return false
        } catch {
            guard version == generation else { return false }
            lastError = error
            loaded = true
            onChange?()
            return false
        }
    }

    /// Replaces everything with the newest page. Returns true when a live page was applied.
    @discardableResult
    public func reload(client: HerdrClient) async -> Bool {
        generation += 1
        let version = generation
        do {
            let page = try await client.agentTranscript(target: target, limit: newestPageTurns, subagent: subagent,
                                                        review: review, topic: topic,
                                                        maxBytes: Self.newestPageBytes)
            guard version == generation else { return false }
            applyNewest(page)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard version == generation else { return false }
            lastError = error
            loaded = true
            isShowingCached = false
            onChange?()
            return false
        }
    }

    /// Paints `page`, the newest page `ContentCache` kept from an earlier launch, while the
    /// first refresh is still out. Only before anything loaded. Its cursors describe the
    /// server as it was, so none are adopted: the refresh then fetches the newest page as
    /// on any first open, and `applyNewest` replaces this one in place. A send waits for
    /// that page too (`prepareOutgoing` needs a real snapshot).
    public func showCached(_ page: AgentTranscriptPage) {
        guard !loaded, !hasSnapshot else { return }
        if let agent = page.agent, !agent.isEmpty { agentName = agent }
        entries = Self.unique(page.entries)
        model = page.model
        plan = page.plan
        subagents = page.subagents ?? []
        reviews = page.reviews ?? []
        ciChecks = page.ciChecks ?? []
        recap = page.recap
        pendingAsk = page.pendingAsk
        working = page.working
        compacting = page.compacting
        loaded = true
        isShowingCached = true
        hasCachedPage = true
        regroup()
    }

    /// The next older page, prepended. A failure is thrown for the caller to show where
    /// the reader asked for it (the top of the list); a page fetched before a reload
    /// replaced the list is dropped. Returns whether this page merged any new older entries.
    /// When `beforeMerge` is provided, it runs synchronously right before the fetched page is
    /// merged so callers can measure the visible change caused by applying this page rather than
    /// changes that landed during the network wait (#897).
    @discardableResult
    public func loadOlder(client: HerdrClient, beforeMerge: (@MainActor () -> Void)? = nil) async throws -> Bool {
        guard hasOlder, !loadingOlder, let before = beforeCursor else { return false }
        loadingOlder = true
        onChange?()
        // Every exit clears the flag; the success path clears it before merging so the
        // change notification that shows the new page also re-enables "Load older".
        defer {
            if loadingOlder {
                loadingOlder = false
                onChange?()
            }
        }
        let version = generation
        let page: AgentTranscriptPage
        do {
            page = try await client.agentTranscript(target: target, before: before, limit: pageTurns,
                                                    subagent: subagent, review: review, topic: topic,
                                                    maxBytes: Self.olderPageBytes)
        } catch AgentTranscriptError.cursorExpired {
            guard version == generation else { return false }
            // The file was replaced under us: the history we hold is no longer pageable.
            hasOlder = false
            beforeCursor = nil
            return false
        } catch {
            guard version == generation, !(error is CancellationError) else { return false }
            throw error
        }
        guard version == generation else { return false }
        loadingOlder = false
        beforeMerge?()
        return mergeOlder(page)
    }

    /// Shows an answer the reader just sent before the server reports it.
    public func noteAnswered(askID: String, option: String) {
        localAnswers[askID] = .options([option])
        if pendingAsk?.id == askID { pendingAsk = nil }
        regroup()
    }

    /// Shows a form answer the reader just sent before the server reports it. `confirmed`
    /// false (`sent_unconfirmed`): the card says it was sent, and the transcript's own
    /// `form_answer` fills in the summary.
    public func noteFormAnswered(askID: String, answers: [AskFormAnswer], confirmed: Bool = true) {
        localAnswers[askID] = confirmed ? .form(answers) : .formSent(answers)
        if pendingAsk?.id == askID { pendingAsk = nil }
        regroup()
    }

    /// Draw the local message before the request starts. This never submits or retries it.
    @discardableResult
    public func stageOutgoing(text: String, author: TranscriptAuthor, files: [TranscriptAttachment] = []) -> String {
        let id = outbox.stage(text: text, author: author, entries: entries, sessionID: sessionID,
                             baselineReady: hasSnapshot, files: files,
                             recoveryInvalidated: recoveryBaselineExpired)
        onChange?()
        return id
    }

    public func updateOutgoing(_ id: String, state: TranscriptSendState, wireText: String? = nil) {
        if let wireText {
            outbox.markWireReady(id, wireText: wireText, baselineEntries: entries)
        }
        outbox.update(id, state: state, now: now(),
                      working: isWorking && lastError == nil && hasSnapshot)
        onChange?()
    }

    /// Takes a message back that the agent never got and that is kept elsewhere.
    public func withdrawOutgoing(_ id: String) {
        outbox.discard(id)
        onChange?()
    }

    /// A first-page send is already visible locally. Establish its history boundary
    /// before writing, so an old identical prompt cannot be mistaken for its echo.
    ///
    /// By default (`requireSnapshot: true`), a failed initial transcript load refuses the send
    /// and marks the staged bubble `.notDelivered`, keeping Guest Chat and Topics (`#853`)
    /// snapshot-gated with visible delivery receipts. Owner Chat explicitly opts into
    /// `requireSnapshot: false` so a failed transcript load discards the un-baselined bubble
    /// (without marking it matched) and lets `agent.prompt` proceed.
    public func prepareOutgoing(_ id: String, client: HerdrClient, requireSnapshot: Bool = true) async -> Bool {
        if !hasSnapshot {
            if refreshing {
                await withCheckedContinuation { refreshWaiters.append($0) }
            } else {
                await refresh(client: client)
            }
        }
        guard hasSnapshot else {
            if !requireSnapshot {
                outbox.discard(id)
                onChange?()
                return true
            }
            updateOutgoing(id, state: .notDelivered("Chat could not load. Retry or use Terminal."))
            return false
        }
        outbox.prepare(id, entries: entries, sessionID: sessionID)
        return true
    }

    // MARK: Merging (internal for tests)

    func applyNewest(_ page: AgentTranscriptPage) {
        let newest = Self.unique(page.entries)
        let outboxBefore = outbox
        outbox.reconcile(page.entries, sessionID: page.sessionID)
        // A reload that brings back exactly what is shown (an expired cursor, a poll racing a
        // reload) has nothing new to draw: no regroup, no change notification.
        let unchanged = loaded && lastError == nil && hasSnapshot
            && newest == entries && (page.before != nil) == hasOlder
            && page.model == model && page.plan == plan && page.recap == recap
            && (page.subagents ?? []) == subagents && (page.reviews ?? []) == reviews
            && (page.ciChecks ?? []) == ciChecks
            && page.pendingAsk == pendingAsk && page.working == working
            && page.compacting == compacting
            && page.sessionID == sessionID && outbox == outboxBefore
        hasSnapshot = true
        recoveryBaselineExpired = false
        snapshotWithoutRelays = !page.askedForRelays
        if let agent = page.agent, !agent.isEmpty { agentName = agent }
        model = page.model
        plan = page.plan
        subagents = page.subagents ?? []
        reviews = page.reviews ?? []
        ciChecks = page.ciChecks ?? []
        recap = page.recap
        entries = newest
        beforeCursor = page.before
        hasOlder = page.before != nil
        afterCursor = page.after
        sessionID = page.sessionID
        pendingAsk = page.pendingAsk
        working = page.working
        compacting = page.compacting
        lastError = nil
        loaded = true
        isShowingCached = false
        if !unchanged {
            regroup()
        }
        onLiveRefresh?()
    }

    @discardableResult
    func mergeOlder(_ page: AgentTranscriptPage) -> Bool {
        let known = Set(entries.map(\.id))
        let fresh = Self.unique(page.entries.filter { !known.contains($0.id) })
        entries = fresh + entries
        beforeCursor = page.before
        hasOlder = page.before != nil
        regroup()
        return !fresh.isEmpty
    }

    /// Merges a live (`after`) page. Most polls bring nothing (or re-send entries unchanged):
    /// then the turns are not regrouped and `onChange` is not called, so the chat does not
    /// redraw for them. Only entries, the open question or whether omp works change the
    /// turns; the model, plan, recap and outbox only need the change notification.
    ///
    /// When the pane's remembered non-owner prompts change, herdr re-sends user entries from
    /// before the cursor that are now marked `origin: "other"`, so a copy served unmarked gets
    /// its mark. A re-sent entry this store holds takes the new copy in place. One it does not
    /// hold is history an older page brings, marked, not a new prompt to append after the
    /// newest turn as a wall of old prompts (#684), so it is dropped. Every other unknown
    /// entry is new and appended whatever its timestamp: the after cursor moves past it, so a
    /// dropped new entry would be lost.
    ///
    /// Which entries are re-sent: those the page lists in `resent` (herdr #452). A herdr that
    /// does not list them re-sent from the whole session before herdr #430, so there an
    /// unknown user entry marked `origin: "other"`, older than the oldest held entry while
    /// older history is still unloaded (`hasOlder`), may be a replay or a new prompt timed
    /// behind the window by a clock rollback (#706); nothing on the page tells them apart, and
    /// dropping a new one while the cursor moves past it loses it (#736). Such a page is not
    /// merged and the cursor stays: this returns false and the caller reloads the newest page,
    /// which holds the new prompt and not the replay.
    @discardableResult
    func mergeAfter(_ page: AgentTranscriptPage) -> Bool {
        let outboxBefore = outbox
        var index: [String: Int] = [:]
        if !page.entries.isEmpty {
            for (position, entry) in entries.enumerated() { index[entry.id] = position }
        }
        let live: [TranscriptEntry]
        if let resent = page.resent {
            let replays = Set(resent)
            live = replays.isEmpty ? page.entries
                : page.entries.filter { index[$0.id] != nil || !replays.contains($0.id) }
        } else {
            if hasOlder, let oldestMs = entries.first?.tsMs, page.entries.contains(where: { entry in
                guard index[entry.id] == nil, case .user(_, _, .other) = entry.kind, entry.tsMs != 0 else {
                    return false
                }
                return entry.tsMs < oldestMs
            }) { return false }
            live = page.entries
        }
        outbox.reconcile(live, sessionID: page.sessionID ?? sessionID)
        var entriesChanged = false
        for entry in live {
            if let position = index[entry.id] {
                guard entries[position] != entry else { continue }
                entries[position] = entry
            } else {
                index[entry.id] = entries.count
                entries.append(entry)
            }
            entriesChanged = true
        }
        if let after = page.after { afterCursor = after }
        if let session = page.sessionID { sessionID = session }
        if let agent = page.agent, !agent.isEmpty { agentName = agent }
        let regroups = entriesChanged || page.pendingAsk != pendingAsk
            || (page.working == nil) != (working == nil)
        let notifies = regroups || page.working != working || page.compacting != compacting
            || page.model != model || page.plan != plan || page.recap != recap
            || (page.subagents ?? []) != subagents || (page.reviews ?? []) != reviews
            || (page.ciChecks ?? []) != ciChecks
            || outbox != outboxBefore || lastError != nil || !loaded
        model = page.model
        plan = page.plan
        subagents = page.subagents ?? []
        reviews = page.reviews ?? []
        ciChecks = page.ciChecks ?? []
        recap = page.recap
        pendingAsk = page.pendingAsk
        working = page.working
        compacting = page.compacting
        lastError = nil
        loaded = true
        if regroups {
            regroup()
        } else if notifies {
            onChange?()
        }
        onLiveRefresh?()
        return true
    }

    private func regroup() {
        // A server-reported answer (or a newer pending question) supersedes the local one.
        for entry in entries {
            if case .ask(let ask) = entry.kind, ask.isSettled { localAnswers[entry.id] = nil }
        }
        let shown = entries.map { entry -> TranscriptEntry in
            guard let local = localAnswers[entry.id], case .ask(let ask) = entry.kind else { return entry }
            return TranscriptEntry(id: entry.id, tsMs: entry.tsMs, kind: .ask(local.applied(to: ask)))
        }
        let pending = pendingAsk.flatMap { localAnswers[$0.id] == nil ? $0 : nil }
        turns = TranscriptGrouping.turns(shown, pendingAsk: pending, working: working != nil,
                                         keepWorkIDs: drawnWorkIDs, jobStartCache: jobStartCache)
        var drawn = Set<String>()
        for turn in turns {
            for case .work(let work) in turn.items { drawn.insert(work.id) }
        }
        drawnWorkIDs = drawn
        onChange?()
    }

    private static func unique(_ entries: [TranscriptEntry]) -> [TranscriptEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
    }
}
