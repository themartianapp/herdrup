import HerdrKit
import Observation
import SwiftUI
import UIKit

/// Who is reading the chat. A guest sees the same conversation without notes or step
/// details (the server leaves them out) and answers omp's questions as the owner does,
/// unless an older host refuses guests that (`ChatModel.answersRefused`).
enum ChatViewer: Equatable {
    case owner
    case guest(name: String, ownerName: String)

    var isGuest: Bool { if case .guest = self { return true } else { return false } }

    var guestPromptReader: GuestPromptReader {
        switch self {
        case .owner: return .owner
        case .guest(let name, let ownerName): return .guest(name: name, ownerName: ownerName)
        }
    }
}

enum ChatStyle {
    /// The answered-question tick and a table's gains: the mockup's `--ok`.
    static let ok = Color(hex: 0x7FC89A)
    /// The readable column: the chat's cap on compact width, and the content sheet's.
    /// On regular width the reader sizes the column (`conversationColumn`).
    static let columnWidth = CGFloat(ConversationColumnWidth.readable)
}

/// Why an answer from the chat did not land, shown under the question.
struct ChatAnswerProblem: Equatable {
    let askID: String
    let message: String
    /// omp's question UI could not be driven from here; the person can still answer it in
    /// the Terminal view by hand.
    let offersTerminal: Bool
}

/// Why a topic suggestion's Start or Not now did not land, shown on its card.
struct ChatSuggestionProblem: Equatable {
    let suggestionID: String
    let message: String
}

/// Owns an `@Observable` `ChatModel` inside a `@StateObject` so SwiftUI's autoclosure builds
/// the model once per view identity rather than allocating and discarding a fresh `ChatModel`
/// on every view init (as `@State(initialValue:)` does).
@MainActor
final class ChatModelOwner: ObservableObject {
    let model: ChatModel
    init(_ model: ChatModel) { self.model = model }
}

/// The Chat view's state for SwiftUI: HerdrKit's `TranscriptStore` republished, plus the
/// in-flight answer. Owned by the page (not the `ChatView`), so switching to the Terminal
/// and back keeps what was loaded.
@MainActor @Observable
final class ChatModel {
    /// omp's "/" commands and their answers (#1321).
    let commands = ChatCommandsModel()
    /// Signing omp in from here, and the messages that wait for it (#1320).
    let signIn = ChatSignInModel()
    private(set) var turns: [TranscriptTurn] = []
    private(set) var working: TranscriptWorking?
    private(set) var compacting: TranscriptCompacting?
    private(set) var outgoing: [TranscriptOutgoingMessage] = []
    /// Outgoing message IDs positively matched against real user entries in the transcript.
    private(set) var matchedOutgoingIDs: Set<String> = []
    private(set) var sessionModel: TranscriptModel?
    private(set) var agentName: String?
    private(set) var hasPendingAsk = false
    private(set) var currentPlan: [TranscriptPlanItem] = []
    /// omp's `task` subagents: running, and finished since the newest prompt.
    private(set) var subagents: [TranscriptSubagent] = []
    /// The gitmoot reviews the agent requested: pending, and finished since the newest prompt.
    private(set) var reviews: [TranscriptReview] = []
    /// CI / check summaries for PRs and workflow runs referenced by the agent (owner only).
    private(set) var ciChecks: [TranscriptCiCheck] = []
    /// Cold CI check IDs still actively fast-polling for their initial GitHub fetch.
    /// Tracked separately so exhausting fast polls on a settled 404 immediately flips
    /// `"Checking…"` to `"Status unknown"` even when the wire payload is unchanged.
    private(set) var activeColdCiCheckIDs: Set<String> = []
    private(set) var recap: TranscriptRecap?
    /// One-shot jump trigger from the per-agent prompt history popover/sheet.
    private(set) var promptJumpToken = 0
    /// Incremented whenever an open ask is answered, dismissed, or found already settled,
    /// so the hosting pane refreshes its header status without waiting for a poll.
    private(set) var askSettledRevision = 0
    /// Not tracked: `promptJumpToken` announces a request, and the reader's scroll clears it
    /// per sample.
    @ObservationIgnored private(set) var pendingPromptJumpTurnID: String?

    func requestPromptJump(turnID: String) {
        pendingPromptJumpTurnID = turnID
        promptJumpToken += 1
    }

    func consumePendingPromptJump() -> String? {
        let turnID = pendingPromptJumpTurnID
        pendingPromptJumpTurnID = nil
        return turnID
    }

    func clearPendingPromptJump() {
        pendingPromptJumpTurnID = nil
    }
    /// Bumped with every change of `turns`, in the same update: the rows drawn from them carry
    /// it (`ChatReplySeenProbe`), so a row's visibility is known to show the content it holds.
    private(set) var turnsRevision = 0
    /// The reply rows on the reader's screen once the chat has landed (`ChatView`), each with
    /// the sample it reported: the prompt history reads a reply once its row is seen, and only
    /// a sample taken at the current `turnsRevision` and `bottomCover` that has held for the
    /// dwell proves that (`PromptLogRowSample.isSeen`). Not tracked: nothing here draws it.
    @ObservationIgnored private(set) var seenReplies: [String: PromptLogRowSample] = [:]
    /// How far the page's composer covers the chat's bottom now, as the page last measured it
    /// (`setComposerCover`). A change outdates every sample taken under the old cover until
    /// its row reports again.
    @ObservationIgnored private(set) var composerCover: Double = 0
    /// How far the status line and its open board cover the chat above the composer (`ChatView`).
    @ObservationIgnored private(set) var statusCover: Double = 0
    /// All that covers the chat's bottom: a row behind it is not on the reader's screen.
    var bottomCover: Double { composerCover + statusCover }
    /// When (`SeenClock`) the turns, the cover, the landed read or whether rows are reported
    /// at all last changed: a reply's dwell starts no earlier (`PromptLogSeenChat`'s `since`).
    @ObservationIgnored private(set) var seenSince: Double = -.infinity
    /// The store holds a fresh, error-free read of the session: a page kept from the last
    /// launch, or one a failed reload left, may not be the session as it is now, so the
    /// prompt history marks nothing from it.
    @ObservationIgnored private(set) var transcriptLanded = false
    /// Called when `seenReplies`, `bottomCover`, `transcriptLanded` or the turns change.
    @ObservationIgnored var onSeenChange: (() -> Void)?

    func setSeenReplies(_ samples: [String: PromptLogRowSample]) {
        guard samples != seenReplies else { return }
        if seenReplies.isEmpty { seenSince = SeenClock.now }
        seenReplies = samples
        onSeenChange?()
    }

    func setComposerCover(_ cover: Double) {
        guard cover != composerCover else { return }
        composerCover = cover
        seenSince = SeenClock.now
        onSeenChange?()
    }

    func setStatusCover(_ cover: Double) {
        guard cover != statusCover else { return }
        statusCover = cover
        seenSince = SeenClock.now
        onSeenChange?()
    }

    var hasPendingSend: Bool {
        outgoing.contains {
            switch $0.state {
            case .sending, .submitted, .unconfirmed: return true
            case .notDelivered, .previousSession, .notSeen: return false
            }
        }
    }
    private(set) var loaded = false
    /// True once at least one live (non-cached, non-failed) transcript snapshot has loaded.
    private(set) var hasSnapshot = false
    /// True while an initial live transcript refresh is in flight before any live snapshot exists.
    private(set) var loadingInitial = false
    /// The chat shows the page kept from the last launch (`TranscriptStore.isShowingCached`).
    private(set) var showingCached = false
    private(set) var failure: String?
    private(set) var manualRefreshing = false
    /// A failed manual refresh, shown until dismissed. A refresh that worked says nothing.
    var refreshFailure: String?
    private(set) var hasOlder = false
    private(set) var loadingOlder = false
    private(set) var olderFailed = false
    private(set) var olderFailureMessage: String?
    private(set) var answeringAskID: String?
    private(set) var answerProblem: ChatAnswerProblem?
    /// The topic suggestion whose Start or Not now is on its way.
    private(set) var suggestionBusyID: String?
    private(set) var suggestionProblem: ChatSuggestionProblem?
    /// The guest's host keeps answers for the owner (a host older than guest answers): it
    /// withheld `answerable` from a question the buttons could answer, or refused a guest's
    /// `agent.answer` or `agent.answer_form` (`guest_forbidden`). A refused menu key is no
    /// such signal (herdrup#714). Questions wait for the owner for the session.
    private(set) var answersRefused = false
    /// The server reads and answers omp's HTML-form asks (`ask_form`); nil until its ping answered.
    private(set) var formsSupported: Bool?
    /// The server serves inline reply images (`transcript_images`); nil until its ping answered.
    private(set) var imagesSupported: Bool?
    /// The server serves `gitmoot.message.show` (owner only); nil until checked.
    private(set) var gitmootMessageShowSupported: Bool?
    /// Full Gitmoot messages loaded on demand for inline agent message bubbles, by message id.
    private(set) var loadedGitmootMessages: [String: GitmootMessage] = [:]
    private(set) var loadingGitmootMessageIDs: Set<String> = []
    private(set) var gitmootMessageErrors: [String: String] = [:]
    @ObservationIgnored private var attemptedAutoGitmootIDs: Set<String> = []
    /// The pending forms' answers in progress, by ask id: in memory, for as long as the ask is
    /// pending, so scrolling and reloading the view keep them. Not tracked: the chat's body
    /// fills it (`formDraft`).
    @ObservationIgnored private var formDrafts: [String: AskFormDraft] = [:]
    /// The server cannot give this agent a transcript (not omp, no session file, an older
    /// server or peer): the page shows the terminal only. Not final: an omp agent answers
    /// `transcript_unsupported` for its first seconds, until its integration reports a
    /// session (#604), so any later answer that is not a refusal clears it again.
    private(set) var unsupported = false
    /// Whether `unsupported` came specifically from a temporary `transcript_unsupported` refusal
    /// (e.g. a fresh omp or agy agent whose session file or conversation DB has not opened yet),
    /// rather than a permanent session refusal such as `guest_forbidden` or `forbidden`.
    private(set) var unsupportedRecoverable = false
    /// The chat's lines, flattened from `turns` and `outgoing` once per change of either
    /// (not per draw), with each row's position by id.
    fileprivate private(set) var rows: [ChatRow] = []
    var rowIDs: [String] { rows.map(\.id) }
    fileprivate private(set) var rowIndex: [String: Int] = [:]
    /// The final agent reply item ID in each turn, used to place the inline Listen affordance.
    fileprivate private(set) var finalReplyIDs: Set<String> = []
    var rowCount: Int { rows.count }
    /// Bumped with every rebuild of `rows`: the chat re-reads which prompt rows it draws, in
    /// order, so the prompt arrows' boundary follows a reload that drops or reorders prompts.
    fileprivate private(set) var rowsRevision = 0

    let store: TranscriptStore
    /// Which sheet the chat has open. Here, not in ChatView, so a sheet survives the chat's
    /// unmount in the background (`ChatPresentation`).
    let presentation: ChatPresentation

    /// `subagent`: the model pages that subagent's own conversation (read-only) instead;
    /// `review`: that gitmoot review's conversation (read-only).
    /// `topic`: the model pages that topic's conversation (`agent.transcript` with `topic`).
    init(target: String, subagent: String? = nil, review: String? = nil, topic: String? = nil) {
        store = TranscriptStore(target: target, subagent: subagent, review: review, topic: topic)
        presentation = ChatPresentation()
        store.onChange = { [weak self] in self?.sync() }
        store.onLiveRefresh = { [weak self] in self?.handleLiveRefresh() }
        #if DEBUG
        SnapshotStress.track(self)
        #endif
    }

    /// omp's question UI is the Inbox's, in the terminal: a subagent's, a review's or a topic's
    /// question is answered there, not from this chat.
    var answersQuestions: Bool { !store.pagesSideConversation && store.topic == nil }

    var target: String { store.target }
    var topic: String? { store.topic }
    var subagent: String? { store.subagent }
    var review: String? { store.review }

    func stageOutgoing(text: String, author: TranscriptAuthor, files: [ComposerAttachment] = []) -> String {
        stagedAt = CACurrentMediaTime()
        let id = store.stageOutgoing(text: text, author: author, files: files.map {
            TranscriptAttachment(id: $0.id.uuidString, name: $0.name, isImage: $0.isImage, messageID: $0.messageID)
        })
        WaitTimesRecorder.shared.sendStarted(id: id)
        followSend()
        return id
    }

    @ObservationIgnored private var openWaitTracker = ChatOpenWaitTracker(recorder: .shared)

    func noteVisible() { openWaitTracker.noteVisible(loaded: store.hasLoadedTranscript) }

    func noteLeft() { openWaitTracker.noteLeft() }

    /// The server took the prompt, whatever it already knows about its delivery.
    func notePromptCallSucceeded(_ id: String?) {
        if let id { WaitTimesRecorder.shared.sendAccepted(id: id) }
    }

    /// When the newest send was staged (`CACurrentMediaTime`). Not tracked: only the
    /// tail follow reads it, per frame.
    @ObservationIgnored private var stagedAt = -CFTimeInterval.infinity
    /// A send was staged moments ago: the tail follow glides with its bubble
    /// (`ChatSendMotion.scrollGlideWindow`).
    var sendIsLanding: Bool { CACurrentMediaTime() - stagedAt < ChatSendMotion.scrollGlideWindow }

    /// Whether the chat is currently open, landed and visible, so newly arriving rows at the
    /// tail should animate in and glide the scroll position.
    @ObservationIgnored private var arrivalTrackingActive = false
    /// Stagger order for rows that arrived in the latest `rebuildRows()` while open.
    @ObservationIgnored private var arrivedOrderByID: [String: Int] = [:]
    /// Stagger order for newly arrived parts (bubbles/answers) inside rows that already stood.
    @ObservationIgnored private var arrivedPartOrderByRowID: [String: [String: Int]] = [:]
    /// When the latest arriving rows landed (`CACurrentMediaTime`).
    @ObservationIgnored private var arrivalAt = -CFTimeInterval.infinity
    /// Arriving rows landed moments ago: the tail follow glides with them.
    var arrivalIsLanding: Bool { CACurrentMediaTime() - arrivalAt < ChatSendMotion.scrollGlideWindow }

    func setArrivalTracking(_ active: Bool) {
        arrivalTrackingActive = active
        arrivedOrderByID.removeAll()
        arrivedPartOrderByRowID.removeAll()
    }

    func arrivalOrder(for rowID: String) -> Int? {
        arrivedOrderByID[rowID]
    }

    func arrivedPartOrders(for rowID: String) -> [String: Int] {
        arrivedPartOrderByRowID[rowID] ?? [:]
    }

    var initialLoadFailed: Bool { store.initialLoadFailed }

    /// Nothing at all to read in the chat.
    var isBlank: Bool { rows.isEmpty && commands.cards.isEmpty && !signIn.hasBubbles }

    func isOutgoingMatched(_ id: String) -> Bool {
        store.isOutgoingMatched(id)
    }

    func canRecoverUnsubmitted(_ id: String?) -> Bool {
        store.canRecoverUnsubmitted(id)
    }

    /// The agent never got it, and it is kept among the waiting messages.
    func withdrawOutgoing(_ id: String) {
        store.withdrawOutgoing(id)
        WaitTimesRecorder.shared.sendFailed(id: id)
    }

    func prepareOutgoing(_ id: String, client: HerdrClient, requireSnapshot: Bool = true) async -> Bool {
        let ready = await store.prepareOutgoing(id, client: client, requireSnapshot: requireSnapshot)
        if !ready { WaitTimesRecorder.shared.sendFailed(id: id) }
        return ready
    }

    func updateOutgoing(_ id: String?, state: TranscriptSendState, wireText: String? = nil) {
        guard let id else { return }
        store.updateOutgoing(id, state: state, wireText: wireText)
        switch state {
        case .submitted: WaitTimesRecorder.shared.sendAccepted(id: id)
        case .notDelivered: WaitTimesRecorder.shared.sendFailed(id: id)
        default: break  // no answer yet
        }
        followSend()
    }

    /// The poll's interval while a send waits to show up in the transcript.
    static let fastPollSeconds: UInt64 = 3
    /// The poll's interval for an open review's sheet that is not working: herdr can serve a
    /// finished run's last cached export while it refreshes the final one (every 5 s), so the
    /// verdict shows within one more read rather than the 30 s backstop.
    static let reviewPollSeconds: UInt64 = 5
    /// The poll's interval while an idle agent still has in-progress (including failing with
    /// pending jobs) or unconfirmed CI checks, so the CI card and an open detail sheet stay
    /// current without waiting for the 30 s backstop.
    static let activeCiPollSeconds: UInt64 = 10
    /// Until when a pending send keeps the poll fast: the minute before an unmatched send
    /// is demoted, plus the poll that demotes it.
    @ObservationIgnored private var fastPollUntil = Date.distantPast
    /// The poll's current sleep; a staged or updated send, or a newly cold CI check, cancels it to poll sooner.
    @ObservationIgnored private var pollWait: Task<Void, Never>?
    /// Duration (ms) of the active `pollWait`, used to avoid cancelling an already-fast sleep.
    @ObservationIgnored private var pollWaitDelayMs: UInt64 = 0
    /// Whether the active `pollWait` is already a `.fastCold` CI poll sleep.
    @ObservationIgnored private var pollWaitIsFastCold = false
    /// Cold-open fast-poll cadence while CI checks wait for their first GitHub fetch (`fetchedMs == nil`).
    @ObservationIgnored private var ciColdPoll = TranscriptCiColdPollSchedule()
    /// Last server session ID observed for `ciColdPoll`, so a new session in the same pane resets
    /// cold-poll attempts while same-session refreshes keep exhausted settled-404 IDs settled.
    @ObservationIgnored private var ciColdPollSessionID: String?

    private func followSend() {
        fastPollUntil = Date().addingTimeInterval(TranscriptOutbox.unseenAfter + TimeInterval(Self.fastPollSeconds))
        pollWait?.cancel()
    }

    @ObservationIgnored private var activeInitialRefreshes = 0

    private func runWithInitialRefreshTracking(_ work: () async -> Void) async {
        let tracked = !store.hasSnapshot
        if tracked {
            activeInitialRefreshes += 1
            if !loadingInitial { loadingInitial = true }
        }
        defer {
            if tracked {
                activeInitialRefreshes = max(0, activeInitialRefreshes - 1)
                if (activeInitialRefreshes == 0 || store.hasSnapshot), loadingInitial {
                    loadingInitial = false
                }
            }
        }
        await work()
    }

    func refresh(client: HerdrClient) async {
        await runWithInitialRefreshTracking {
            showKeptPage(client: client)
            await store.refresh(client: client)
        }
    }

    /// A cold start (slow-network fix 4): the newest page this agent's chat showed last
    /// time, from disk, until the first refresh replaces it. Only onto an empty chat, and
    /// never a topic's (the cache keeps the Inbox's page only).
    private func showKeptPage(client: HerdrClient) {
        guard !store.loaded, store.topic == nil,
              let page = client.contentCache?.transcript(target: store.target, subagent: store.subagent,
                                                         review: store.review)
        else { return }
        store.showCached(page)
    }

    func manualRefresh(client: HerdrClient) async {
        guard !manualRefreshing else { return }
        manualRefreshing = true
        refreshFailure = nil
        await runWithInitialRefreshTracking {
            await store.refresh(client: client)
        }
        manualRefreshing = false
        refreshFailure = failure.map { "Refresh failed: \($0)" }
    }

    /// Snapshot of visible row IDs captured synchronously right before `store.loadOlder` merges
    /// its fetched page, so scroll-anchor restoration reflects only the visible change caused by
    /// applying that page rather than updates that arrived across the network wait (#897).
    @ObservationIgnored private var rowIDsBeforeOlderMerge: [String]?

    @discardableResult
    func loadOlder(client: HerdrClient) async -> ChatPromptJumpCoordinator.OlderPage {
        olderFailed = false
        olderFailureMessage = nil
        rowIDsBeforeOlderMerge = nil
        defer { rowIDsBeforeOlderMerge = nil }
        do {
            let stored = try await store.loadOlder(client: client) { [weak self] in
                self?.rowIDsBeforeOlderMerge = self?.rows.map(\.id)
            }
            guard stored, let before = rowIDsBeforeOlderMerge else { return .nothing }
            return rows.map(\.id) == before ? .entriesOnly : .rows
        } catch {
            olderFailed = true
            olderFailureMessage = Self.describeOlderFailure(error)
            return .nothing
        }
    }

    private static func describeOlderFailure(_ error: Error) -> String {
        if let transcriptError = error as? AgentTranscriptError {
            switch transcriptError {
            case .agentNotFound: return "This agent is gone."
            case .unavailable: return "The agent's conversation can't be read right now."
            case .conversationMissing: return "This conversation could not be found on the machine."
            default: break
            }
        }
        return AgentPromptHistoryOlderState.defaultFailureMessage
    }

    /// Answers omp's open question with one of its options. The card shows the choice at
    /// once; a refusal puts the buttons back with the reason.
    func answer(client: HerdrClient, askID: String, option: String) async {
        guard answeringAskID == nil, answersQuestions else { return }
        answeringAskID = askID
        answerProblem = nil
        defer { answeringAskID = nil }
        var settled = false
        do {
            _ = try await client.agentAnswer(target: target, askID: askID, option: option)
            store.noteAnswered(askID: askID, option: option)
            settled = true
        } catch let error as APIError {
            switch error.code {
            case "ask_not_pending":
                // Answered elsewhere (the terminal, the lock screen): the refresh shows it.
                settled = true
            case "guest_forbidden":
                // An older host that keeps answers for the owner: wait for them, as before.
                answersRefused = true
            case "selection_mismatch":
                answerProblem = ChatAnswerProblem(
                    askID: askID, message: "The options changed. Check the question in the Terminal.",
                    offersTerminal: true)
            default:
                answerProblem = ChatAnswerProblem(
                    askID: askID,
                    message: error.asksForTerminalAnswer
                        ? "This question can't be answered from the chat."
                        : "Couldn't answer: \(error.message)",
                    offersTerminal: error.asksForTerminalAnswer)
            }
        } catch is CancellationError {
            return
        } catch {
            answerProblem = ChatAnswerProblem(askID: askID, message: "Couldn't reach the agent. Try again.",
                                              offersTerminal: false)
        }
        if settled {
            client.noteAgentListChanged()
            askSettledRevision &+= 1
        }
        await store.refresh(client: client)
    }

    /// The draft for a pending form ask, made on first use.
    func formDraft(askID: String, form: AskForm) -> AskFormDraft {
        if let draft = formDrafts[askID], draft.form == form { return draft }
        let draft = AskFormDraft(form: form)
        formDrafts[askID] = draft
        return draft
    }

    func probeFormSupport(client: HerdrClient) async {
        let supported = await client.advertisesAskForm()
        if formsSupported != supported { formsSupported = supported }
    }

    func probeImageSupport(client: HerdrClient) async {
        let supported = await client.advertisesTranscriptImages()
        if imagesSupported != supported { imagesSupported = supported }
    }

    func probeGitmootMessageShowSupport(client: HerdrClient, isGuest: Bool) async {
        if isGuest {
            if gitmootMessageShowSupported != false { gitmootMessageShowSupported = false }
            return
        }
        let supported = await client.advertisesGitmootMessageShow()
        if gitmootMessageShowSupported != supported { gitmootMessageShowSupported = supported }
    }

    func gitmootMessage(for id: String) -> GitmootMessage? {
        guard !id.isEmpty else { return nil }
        return loadedGitmootMessages[id] ?? GitmootMessageCache.shared.message(for: id)
    }

    /// Loads one full Gitmoot message on demand (owner only, once per automatic load).
    /// Returns true when the message is loaded (from cache or server), false otherwise.
    @discardableResult
    func loadGitmootMessage(
        id: String,
        client: HerdrClient,
        isGuest: Bool,
        automatic: Bool,
        animation: Animation? = nil
    ) async -> Bool {
        guard !isGuest, !id.isEmpty else { return false }
        if let cached = GitmootMessageCache.shared.message(for: id) {
            if loadedGitmootMessages[id] != cached {
                if let animation {
                    withAnimation(animation) { loadedGitmootMessages[id] = cached }
                } else {
                    loadedGitmootMessages[id] = cached
                }
            }
            gitmootMessageErrors[id] = nil
            return true
        }
        if automatic, !attemptedAutoGitmootIDs.insert(id).inserted { return false }
        guard !loadingGitmootMessageIDs.contains(id) else { return false }
        let supported: Bool
        if let known = gitmootMessageShowSupported {
            supported = known
        } else {
            supported = await client.advertisesGitmootMessageShow()
            gitmootMessageShowSupported = supported
        }
        guard supported else {
            gitmootMessageErrors[id] = GitmootMessageError.unsupported.plainReason
            return false
        }
        loadingGitmootMessageIDs.insert(id)
        gitmootMessageErrors[id] = nil
        let epoch = GramView.Downloads.currentEpoch
        defer { loadingGitmootMessageIDs.remove(id) }
        do {
            let msg = try await client.gitmootMessageShow(id: id)
            GitmootMessageCache.shared.store(msg, epoch: epoch)
            if let animation {
                withAnimation(animation) { loadedGitmootMessages[id] = msg }
            } else {
                loadedGitmootMessages[id] = msg
            }
            return true
        } catch is CancellationError {
            return false
        } catch let error as GitmootMessageError {
            gitmootMessageErrors[id] = error.plainReason
            return false
        } catch let error as APIError {
            gitmootMessageErrors[id] = GitmootMessageError.from(error).plainReason
            return false
        } catch {
            gitmootMessageErrors[id] = error.localizedDescription
            return false
        }
    }

    /// Answers omp's pending form with the fields the person changed (`agent.answer_form`).
    /// The card shows the answers at once; a refusal keeps the draft, on the refused field's
    /// step when herdr names one.
    func answerForm(client: HerdrClient, askID: String, draft: AskFormDraft) async {
        guard answeringAskID == nil, answersQuestions else { return }
        answeringAskID = askID
        answerProblem = nil
        draft.errors = [:]
        defer { answeringAskID = nil }
        var settled = false
        do {
            let result = try await client.agentAnswerForm(target: target, askID: askID, values: draft.values)
            switch result.status {
            case .answered:
                store.noteFormAnswered(askID: askID, answers: result.answers.isEmpty ? draft.localAnswers : result.answers)
            case .sentUnconfirmed:
                store.noteFormAnswered(askID: askID, answers: draft.localAnswers, confirmed: false)
            }
            formDrafts[askID] = nil
            settled = true
        } catch let error as AgentAnswerFormError {
            switch error {
            case .notPending:
                // Answered elsewhere (the terminal, the lock screen): the refresh shows it.
                settled = true
            case .invalid(let field, let reason):
                let onItsStep = draft.reject(field: field, reason: reason)
                if error.asksForTerminalAnswer {
                    // A value only the Terminal can enter: the step says why, and offers it.
                    answerProblem = ChatAnswerProblem(askID: askID, message: "This answer can't be sent from the chat.",
                                                      offersTerminal: true)
                } else if !onItsStep {
                    // The text before ": " named no field of this form: herdr's whole message.
                    let message = field.map { "\($0): \(reason)" } ?? reason
                    answerProblem = ChatAnswerProblem(askID: askID, message: "Couldn't answer: \(message)",
                                                      offersTerminal: false)
                }
            case .moved:
                answerProblem = ChatAnswerProblem(
                    askID: askID, message: "The form changed in the Terminal. Finish it there.", offersTerminal: true)
            case .unsupported:
                answerProblem = ChatAnswerProblem(
                    askID: askID, message: "This form can't be answered from the chat.", offersTerminal: true)
            case .refused(let refusal):
                if refusal.code == "guest_forbidden" {
                    answersRefused = true
                } else {
                    answerProblem = ChatAnswerProblem(askID: askID, message: "Couldn't answer: \(refusal.message)",
                                                      offersTerminal: false)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            answerProblem = ChatAnswerProblem(askID: askID, message: "Couldn't reach the agent. Try again.",
                                              offersTerminal: false)
        }
        if settled {
            client.noteAgentListChanged()
            askSettledRevision &+= 1
        }
        await store.refresh(client: client)
    }

    /// Dismisses omp's pending ask (`agent.dismiss_ask`, Esc in its dialog): the refresh
    /// shows it cancelled. An ask already gone (answered elsewhere, or replaced) refreshes
    /// silently; other refusals show on the card like an answer's.
    func dismissAsk(client: HerdrClient, askID: String) async {
        guard answeringAskID == nil, answersQuestions else { return }
        answeringAskID = askID
        answerProblem = nil
        defer { answeringAskID = nil }
        var settled = false
        do {
            _ = try await client.agentDismissAsk(target: target, askID: askID)
            formDrafts[askID] = nil
            settled = true
        } catch let error as AgentDismissAskError {
            switch error {
            case .alreadyAnswered:
                settled = true
            case .refused(let refusal):
                answerProblem = ChatAnswerProblem(askID: askID, message: "Couldn't dismiss: \(refusal.message)",
                                                  offersTerminal: false)
            }
        } catch is CancellationError {
            return
        } catch {
            answerProblem = ChatAnswerProblem(askID: askID, message: "Couldn't reach the agent. Try again.",
                                              offersTerminal: false)
        }
        if settled {
            client.noteAgentListChanged()
            askSettledRevision &+= 1
        }
        await store.refresh(client: client)
    }

    // MARK: Topic suggestions

    /// Start: the agent starts the suggested topic with the messages it picked
    /// (`agent.topics.accept_suggestion`). Returns the topic's id, to open it; nil when it did
    /// not start (the reason is on the card). Someone else's earlier Start opens that topic.
    func acceptSuggestion(client: HerdrClient, suggestionID: String) async -> String? {
        guard suggestionBusyID == nil, answersQuestions else { return nil }
        suggestionBusyID = suggestionID
        suggestionProblem = nil
        defer { suggestionBusyID = nil }
        var topicID: String?
        do {
            topicID = try await client.agentTopicsAcceptSuggestion(target: target, suggestionID: suggestionID).topicID
            settleLocally(suggestionID, state: .accepted, topicID: topicID)
        } catch is CancellationError {
            return nil
        } catch {
            suggestionProblem = ChatSuggestionProblem(suggestionID: suggestionID,
                                                      message: "Couldn't start it: " + TopicsModel.describe(error))
        }
        await store.refresh(client: client)
        return topicID
    }

    /// Dismiss on the couldn't-start note under a suggestion card: the note goes; the
    /// suggestion stays open, so Start can be tried again.
    func clearSuggestionProblem() {
        suggestionProblem = nil
    }

    /// Not now (`agent.topics.dismiss_suggestion`): the card turns into one quiet line.
    func dismissSuggestion(client: HerdrClient, suggestionID: String) async {
        guard suggestionBusyID == nil, answersQuestions else { return }
        suggestionBusyID = suggestionID
        suggestionProblem = nil
        defer { suggestionBusyID = nil }
        do {
            try await client.agentTopicsDismissSuggestion(target: target, suggestionID: suggestionID)
            settleLocally(suggestionID, state: .dismissed, topicID: nil)
        } catch is CancellationError {
            return
        } catch {
            suggestionProblem = ChatSuggestionProblem(suggestionID: suggestionID,
                                                      message: "Couldn't set it aside: " + TopicsModel.describe(error))
        }
        await store.refresh(client: client)
    }

    /// Keeps the chat current while it is on screen: the agent's own events where the
    /// server sends them (owner), a 3 s poll while a send waits to show up in the
    /// transcript or while omp works, and a slow poll otherwise as a backstop for a missed
    /// event (and for guests, who have no event stream). A topic's chat follows that topic's
    /// `agent.topics.changed` events instead of the pane's status.
    func follow(client: HerdrClient, paneID: String?) async {
        await runWithInitialRefreshTracking {
            showKeptPage(client: client)
            await store.refresh(client: client)
        }
        await withTaskGroup(of: Void.self) { group in
            if let paneID {
                if let topic = store.topic {
                    group.addTask { await self.followTopicEvents(client: client, topic: topic) }
                } else {
                    group.addTask { await self.followEvents(client: client, paneID: paneID) }
                }
            }
            group.addTask { await self.poll(client: client) }
        }
    }

    private enum PollWaitOutcome {
        case woken
        case ready
    }

    private func poll(client: HerdrClient) async {
        while !Task.isCancelled {
            let outcome = await waitForPoll()
            guard !Task.isCancelled else { return }
            switch outcome {
            case .woken:
                // A send or newly cold CI check woke the sleep: start over at the faster interval
                // without running a refresh or consuming a cold-poll attempt on the cancelled sleep.
                continue
            case .ready:
                await store.refresh(client: client)
            }
        }
    }

    /// Gaps between polls while the server refuses this transcript (`transcript_unsupported`),
    /// in seconds, the last one repeating: an agent or session that is still starting answers so
    /// for its first seconds, and a mounted chat recovers by itself (herdrup#775).
    static let recoveryPollSeconds: [UInt64] = [1, 2, 4, 8, 15, 30]
    @ObservationIgnored private var recoveryAttempt = 0

    /// Sleeps until the next poll is due. Returns `.woken` when a staged/updated send or newly
    /// cold CI check cut the sleep short, or `.ready` when the sleep finished cleanly.
    private func waitForPoll() async -> PollWaitOutcome {
        let delayMs: UInt64
        let isFastColdWait: Bool
        if unsupported {
            if hasPendingSend && Date() < fastPollUntil {
                delayMs = Self.fastPollSeconds * 1_000
            } else {
                let delays = Self.recoveryPollSeconds
                delayMs = delays[min(recoveryAttempt, delays.count - 1)] * 1_000
                recoveryAttempt += 1
            }
            isFastColdWait = false
        } else {
            recoveryAttempt = 0
            let ciDecision = ciColdPoll.nextPoll(for: ciChecks)
            if case .fastCold(let fastDelayMs, _) = ciDecision {
                delayMs = fastDelayMs
                isFastColdWait = true
            } else if hasPendingSend && Date() < fastPollUntil {
                delayMs = Self.fastPollSeconds * 1_000
                isFastColdWait = false
            } else if store.isWorking || store.isCompacting {
                delayMs = 3_000
                isFastColdWait = false
            } else if store.review != nil {
                delayMs = Self.reviewPollSeconds * 1_000
                isFastColdWait = false
            } else if case .normalActive(let activeDelayMs) = ciDecision {
                delayMs = activeDelayMs
                isFastColdWait = false
            } else {
                delayMs = 30_000
                isFastColdWait = false
            }
        }
        let wait = Task<Void, Never> {
            try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
            return
        }
        pollWait = wait
        pollWaitDelayMs = delayMs
        pollWaitIsFastCold = isFastColdWait
        await withTaskCancellationHandler {
            await wait.value
        } onCancel: {
            wait.cancel()
        }
        if pollWait == wait {
            pollWait = nil
            pollWaitDelayMs = 0
            pollWaitIsFastCold = false
        }
        return wait.isCancelled ? .woken : .ready
    }

    private func followEvents(client: HerdrClient, paneID: String) async {
        let subscriptions = [Subscription(.paneAgentStatusChanged, paneID: paneID),
                             Subscription(.paneTurnCompleted, paneID: paneID)]
        while !Task.isCancelled {
            do {
                for try await line in client.subscribe(subscriptions) {
                    if case .event = line { await store.refresh(client: client) }
                }
            } catch is APIError {
                return   // the server refuses the subscription: polling alone keeps up
            } catch {}
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    private func followTopicEvents(client: HerdrClient, topic: String) async {
        while !Task.isCancelled {
            do {
                for try await line in client.subscribeTopicChanges() {
                    if case .changed(let change) = line, change.topicID == topic {
                        await store.refresh(client: client)
                    }
                }
            } catch is APIError {
                return   // the server refuses the subscription: polling alone keeps up
            } catch {}
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    /// Open suggestions as `agent.topics.list` reports them (the page's `TopicsModel`). One
    /// shows in the chat at once; its `topic_suggestion` entry reaches the transcript only after
    /// the Inbox's turn ends and then replaces it (same id).
    @ObservationIgnored private var listedSuggestions: [AgentTopicSuggestion] = []

    /// One `agent.topics.list` answer. `reopened`: the settled suggestions it puts back to open
    /// (an accepted topic that failed to start), whose local line yields to the card.
    func setListedSuggestions(_ suggestions: [AgentTopicSuggestion], reopened: [String]) {
        guard answersQuestions else { return }
        var changed = suggestions != listedSuggestions
        listedSuggestions = suggestions
        for id in reopened where settledSuggestions.removeValue(forKey: id) != nil { changed = true }
        if changed { rebuildRows() }
    }

    /// Whether neighbouring agent messages fold into one line (`ChatPreference.foldAgentMessagesKey`).
    @ObservationIgnored private var foldAgentMessages: Bool = ChatPreference.foldAgentMessages
    /// Whether detailed work steps (including wait-only steps under a job timeline) are shown.
    @ObservationIgnored private var showDetails: Bool = ChatPreference.showDetails

    func setFoldAgentMessages(_ folded: Bool) {
        guard foldAgentMessages != folded else { return }
        foldAgentMessages = folded
        rebuildRows()
    }

    func setShowDetails(_ value: Bool) {
        guard showDetails != value else { return }
        showDetails = value
        rebuildRows()
    }

    @ObservationIgnored private let noteReader = AgentNoteReader()

    private func rebuildRows() {
        let previousRowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let previousIDs = Set(previousRowsByID.keys)
        let nextRows = ChatRow.rows(
            turns: turns,
            outgoing: outgoing,
            listed: listedSuggestions,
            settled: settledSuggestions,
            folded: foldAgentMessages,
            showDetails: showDetails,
            reader: noteReader
        )
        let nextIndex = Dictionary(nextRows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        if arrivalTrackingActive, loaded, !previousIDs.isEmpty {
            let arrivedIDs = AgentMessages.arrivedRowIDs(before: previousIDs, current: nextRows.map(\.id))
            var nextArrived: [String: Int] = [:]
            var nextArrivedParts: [String: [String: Int]] = [:]
            var order = 0
            for row in nextRows {
                guard let prev = previousRowsByID[row.id] else { continue }
                let newParts: [String]
                switch (prev, row) {
                case (.agentMessages(let oldGroup), .agentMessages(let newGroup)):
                    newParts = AgentMessages.arrivedPartKeys(before: oldGroup, after: newGroup)
                case (.agentSent(let oldSent), .agentSent(let newSent)):
                    newParts = AgentMessages.arrivedPartKeys(before: oldSent, after: newSent)
                case (.agentGroup(let oldGroup), .agentGroup(let newGroup)):
                    newParts = AgentMessages.arrivedPartKeys(before: oldGroup, after: newGroup)
                default:
                    newParts = []
                }
                if !newParts.isEmpty {
                    var partOrders: [String: Int] = [:]
                    for key in newParts {
                        partOrders[key] = order
                        order += 1
                    }
                    nextArrivedParts[row.id] = partOrders
                }
            }
            for id in arrivedIDs {
                guard let idx = nextIndex[id] else { continue }
                switch nextRows[idx] {
                case .agentMessages, .agentSent, .agentQuiet, .agentGroup, .item(.reply):
                    nextArrived[id] = order
                    order += 1
                default:
                    break
                }
            }
            arrivedOrderByID = nextArrived
            arrivedPartOrderByRowID = nextArrivedParts
            if !nextArrived.isEmpty || !nextArrivedParts.isEmpty {
                arrivalAt = CACurrentMediaTime()
            }
        } else {
            arrivedOrderByID.removeAll()
            arrivedPartOrderByRowID.removeAll()
        }
        rows = nextRows
        rowIndex = nextIndex
        // Messages loaded above a group or a quiet row join it and give it their id; its rows
        // are still found under the ids they had.
        for (index, row) in nextRows.enumerated() {
            for id in row.joinedIDs where rowIndex[id] == nil { rowIndex[id] = index }
        }
        var finals = Set<String>()
        for turn in turns {
            if let lastReply = turn.items.last(where: { if case .reply = $0 { return true }; return false }) {
                finals.insert(lastReply.id)
            }
        }
        finalReplyIDs = finals
        rowsRevision &+= 1
    }

    /// Suggestions this reader started or set aside, by id, shown compactly at once; the
    /// transcript's entry (same id) replaces each when it arrives. Not tracked: a change
    /// rebuilds `rows`, which the chat draws (herdrup#790).
    @ObservationIgnored private var settledSuggestions: [String: TranscriptTopicSuggestion] = [:]
    /// A Start or Not now went through: the page's `TopicsModel` keeps which are settled.
    @ObservationIgnored var onSuggestionSettled: (@MainActor (String) -> Void)?

    private func settleLocally(_ id: String, state: TopicSuggestionState, topicID: String?) {
        onSuggestionSettled?(id)
        let known = listedSuggestions.first { $0.id == id }.map {
            TranscriptTopicSuggestion(title: $0.title, reason: $0.reason, messageIDs: $0.messageIDs, state: .open)
        } ?? turns.lazy.flatMap(\.items).compactMap { item -> TranscriptTopicSuggestion? in
            if case .topicSuggestion(let itemID, let s) = item, itemID == id { return s }
            return nil
        }.first
        guard let known else { return }
        settledSuggestions[id] = TranscriptTopicSuggestion(title: known.title, reason: known.reason,
                                                           messageIDs: known.messageIDs, state: state,
                                                           topicID: topicID, by: "owner")
        rebuildRows()
    }

    /// Republishes the store. Each value is assigned only when it changed: an equal
    /// assignment still notifies the views that read it, which redraws them.
    private func sync() {
        let wasWorking = working != nil
        let turnsChanged = store.turns != turns
        let outgoingChanged = store.outbox.messages != outgoing
        if turnsChanged {
            turns = store.turns
            turnsRevision += 1
            seenSince = SeenClock.now
        }
        if outgoingChanged { outgoing = store.outbox.messages }
        if turnsChanged || outgoingChanged { rebuildRows() }
        if store.outbox.matchedOutgoingIDs != matchedOutgoingIDs {
            for id in store.outbox.matchedOutgoingIDs.subtracting(matchedOutgoingIDs) {
                WaitTimesRecorder.shared.sendShown(id: id)
            }
            matchedOutgoingIDs = store.outbox.matchedOutgoingIDs
        }
        assign(\.working, store.working)
        assign(\.compacting, store.compacting)
        // A follow-up queued during a long turn paused its 60 s unseen clock while the agent
        // worked; once the turn ends, keep fast polling alive through the post-turn window.
        if wasWorking && store.working == nil && hasPendingSend {
            followSend()
        }
        assign(\.sessionModel, store.model)
        assign(\.agentName, store.agentName)
        assign(\.hasPendingAsk, store.pendingAsk != nil)
        assign(\.currentPlan, store.currentPlan)
        assign(\.subagents, store.subagents)
        assign(\.reviews, store.reviews)
        assign(\.ciChecks, store.ciChecks)
        assign(\.recap, store.recap)
        assign(\.hasOlder, store.hasOlder)
        assign(\.loadingOlder, store.loadingOlder)
        assign(\.loaded, store.loaded)
        assign(\.hasSnapshot, store.hasSnapshot)
        if store.hasSnapshot, loadingInitial { loadingInitial = false }
        assign(\.showingCached, store.isShowingCached)
        // Only a guest of a host older than guest answers is ever withheld an answerable question.
        if store.pendingAsk?.isWithheldFromCaller == true { assign(\.answersRefused, true) }
        if let error = store.lastError as? AgentTranscriptError {
            switch error {
            case .unsupported:
                assign(\.unsupported, true)
                assign(\.unsupportedRecoverable, true)
                assign(\.failure, nil)
            case .agentNotFound:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "This agent is gone.")
            case .unavailable:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "The agent's conversation can't be read right now.")
            case .conversationMissing:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "This conversation could not be found on the machine.")
            case .cursorExpired:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, nil)
            case .subagentNotFound:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "This subagent's conversation can't be found.")
            case .reviewNotFound:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "This review's conversation can't be found.")
            case .reviewUnavailable:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "gitmoot can't read this review's conversation right now.")
            case .topicNotFound:
                assign(\.unsupported, false)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, "This topic's conversation can't be found.")
            }
        } else if let error = store.lastError {
            // A guest whose host refuses the method for guests: the Chat tab goes away for the
            // session and does not enter the temporary transcript_unsupported recovery loop.
            // Any other transient transport/internal error leaves `unsupported` and
            // `unsupportedRecoverable` unchanged so recovery survives a dropped poll.
            let code = (error as? APIError)?.code
            if code == "forbidden" || code == "guest_forbidden" {
                assign(\.unsupported, true)
                assign(\.unsupportedRecoverable, false)
                assign(\.failure, nil)
            } else {
                assign(\.failure, "Couldn't load the chat.")
            }
        } else {
            assign(\.unsupported, false)
            assign(\.unsupportedRecoverable, false)
            assign(\.failure, nil)
        }
        openWaitTracker.update(loaded: store.hasLoadedTranscript, cached: store.isShowingCached,
                               unsupported: unsupported)
        let landed = store.hasSnapshot && !store.isShowingCached && store.lastError == nil
        if turnsChanged || landed != transcriptLanded {
            if landed != transcriptLanded { seenSince = SeenClock.now }
            transcriptLanded = landed
            onSeenChange?()
        }
    }

    /// Reconciles cold CI check tracking on every completed live server refresh (`.fastCold`,
    /// working-agent polling, SSE events, or manual refresh) so settled 404s transition from
    /// `"Checking…"` to `"Status unknown"` even while the agent is working, without consuming
    /// attempts on cancelled sleeps, failed refreshes, or disk-cached snapshots.
    private func handleLiveRefresh() {
        if let nextSession = store.sessionID {
            if let prevSession = ciColdPollSessionID, prevSession != nextSession {
                ciColdPoll.reset()
            }
            ciColdPollSessionID = nextSession
        }
        let hasNewColdCi = ciColdPoll.recordLiveRefresh(checks: store.ciChecks)
        assign(\.activeColdCiCheckIDs, ciColdPoll.checkingIDs(for: store.ciChecks))
        if hasNewColdCi,
           !pollWaitIsFastCold,
           pollWaitDelayMs > Self.fastPollSeconds * 1_000 {
            pollWait?.cancel()
        } else if store.isCompacting, pollWaitDelayMs > 3_000 {
            pollWait?.cancel()
        }
    }

    private func assign<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<ChatModel, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

/// The chat sheet that is open, and over what. `ChatModel` owns it and the page presents it
/// (`chatSheets`), both above ChatView, which unmounts in the background
/// (`ScenePhase.mountsChat`): a sheet open then is still open on return. Its own object, so
/// opening a sheet redraws neither the chat nor the page.
@MainActor
final class ChatPresentation: ObservableObject {
    enum Sheet: Identifiable {
        case note(TranscriptNote, tsMs: UInt64, jobTitle: String? = nil)
        case question(id: String)
        case selectText(ChatSelectableText)
        case subagent(TranscriptSubagent)
        case review(TranscriptReview)
        case ciCheck(id: String, initial: TranscriptCiCheck)

        var id: String {
            switch self {
            case .note(let note, _, let jobTitle): "note:\(jobTitle ?? "")\n\(note.title)\n\(note.body)"
            case .question(let id): "question:\(id)"
            case .selectText(let text): "text:\(text.id)"
            case .subagent(let subagent): "subagent:\(subagent.id)"
            case .review(let review): "review:\(review.runID)"
            case .ciCheck(let id, _): "ci:\(id)"
            }
        }
    }

    @Published var sheet: Sheet?
}

/// A turn's prompt as its row draws it: only what the bubble shows, so comparing rows
/// does not compare the turn's whole work.
private struct ChatPrompt: Equatable {
    /// The turn's id.
    let id: String
    let text: String
    let author: TranscriptAuthor?
    let attachment: GramAttachmentPrompt.Parsed?
    let tsMs: UInt64
}

/// One line of the chat list, flattened from the turns so every row scrolls by id.
/// Built once per change of the transcript (`ChatModel.rows`); an unchanged entry gives an
/// equal row with the same id, so its view is not redrawn.
private enum ChatRow: Identifiable, Equatable {
    case day(id: String, ms: UInt64)
    case prompt(ChatPrompt)
    case item(TranscriptItem)
    case agentMessages(AgentMessagesRow)
    case agentSent(AgentSentRow)
    case agentQuiet(AgentQuietRow)
    case agentGroup(AgentGroupRow)
    case outgoing(TranscriptOutgoingMessage)
    /// Where an open topic suggestion's subject began: a quiet line before its first message.
    case mark(suggestionID: String, title: String)

    var hasRunningStep: Bool {
        guard case .item(.work(let work)) = self else { return false }
        return work.live && work.steps.contains { $0.status == .running }
    }

    var id: String {
        switch self {
        case .day(let id, _): return "day:" + id
        case .prompt(let prompt): return "prompt:" + prompt.id
        case .item(let item): return "item:" + item.id
        case .agentMessages(let group): return "item:" + group.id
        case .agentSent(let group): return "item:" + group.id
        case .agentQuiet(let group): return "item:" + group.id
        case .agentGroup(let group): return "item:" + group.id
        case .outgoing(let message): return "outgoing:" + message.id
        case .mark(let suggestionID, _): return "mark:" + suggestionID
        }
    }

    /// Ids of the rows that joined this one, whose first one names it.
    var joinedIDs: [String] {
        switch self {
        case .agentGroup(let group): return group.rows.flatMap(\.rowIDs).map { "item:" + $0 }
        case .agentQuiet(let group): return group.rowIDs.map { "item:" + $0 }
        case .item(.job(let job)): return job.joinedIDs.map { "item:" + $0 }
        case .item(.team(let team)): return team.joinedIDs.map { "item:" + $0 }
        default: return []
        }
    }

    /// `listed`: open suggestions from `agent.topics.list`, drawn at the end of the chat until
    /// their transcript entry (same id) arrives and takes over.
    static func rows(turns: [TranscriptTurn], outgoing: [TranscriptOutgoingMessage],
                     listed: [AgentTopicSuggestion] = [],
                     settled: [String: TranscriptTopicSuggestion] = [:],
                     folded: Bool = ChatPreference.defaultFoldAgentMessages,
                     showDetails: Bool = ChatPreference.defaultShowDetails,
                     reader: AgentNoteReader = AgentNoteReader()) -> [ChatRow] {
        var inTranscript = Set<String>()
        var open: [(id: String, suggestion: TranscriptTopicSuggestion)] = []
        for turn in turns {
            for case .topicSuggestion(let id, let suggestion) in turn.items {
                inTranscript.insert(id)
                if suggestion.state == .open { open.append((id, suggestion)) }
            }
        }
        let pending = listed.filter { !inTranscript.contains($0.id) && settled[$0.id] == nil }.map {
            (id: $0.id, suggestion: TranscriptTopicSuggestion(title: $0.title, reason: $0.reason,
                                                              messageIDs: $0.messageIDs, state: .open))
        }
        let local = settled.filter { !inTranscript.contains($0.key) }.sorted { $0.key < $1.key }
        // Each open suggestion marks the first message the agent picked for it.
        var marks: [String: ChatRow] = [:]
        for (id, suggestion) in open + pending {
            guard let first = suggestion.messageIDs.first, marks[first] == nil else { continue }
            marks[first] = .mark(suggestionID: id, title: suggestion.title)
        }
        var rows: [ChatRow] = []
        var previousMs: UInt64?
        for turn in turns {
            if turn.prompt != nil, turn.startMs > 0 {
                if ChatDay.needsSeparator(previousMs: previousMs, ms: turn.startMs) {
                    rows.append(.day(id: turn.id, ms: turn.startMs))
                }
                previousMs = turn.startMs
                if let mark = marks[turn.id] { rows.append(mark) }
                rows.append(.prompt(ChatPrompt(id: turn.id, text: turn.promptText ?? "", author: turn.promptAuthor,
                                               attachment: turn.attachmentPrompt, tsMs: turn.startMs)))
            }
            for item in turn.items {
                if let mark = marks[item.id] { rows.append(mark) }
                rows.append(.item(item))
            }
        }
        rows += local.map { .item(.topicSuggestion(id: $0.key, $0.value)) }
        rows += pending.map { .item(.topicSuggestion(id: $0.id, $0.suggestion)) }
        rows.append(contentsOf: outgoing.map(ChatRow.outgoing))
        let visibleRows = JobTimeline.filteringWaitWork(rows, showDetails: showDetails) { row in
            switch row {
            case .item(.job(let job)): return .job(job)
            case .item(.work(let work)): return .work(work)
            case .item(.note), .item(.plan), .item(.team): return .passing
            default: return .other
            }
        }
        let inputs: [AgentMessageInput<ChatRow>] = visibleRows.map { row in
            switch row {
            case .item(.note(let id, let tsMs, let note)) where note.source == .gitmoot:
                return .agentNote(id: id, tsMs: tsMs, note: note)
            case .item(.work(let work)):
                return .work(steps: work.steps, payload: row)
            default:
                return .other(row)
            }
        }
        return AgentMessages.rows(inputs, folded: folded, reader: reader).map { output in
            switch output {
            case .messages(let group): return .agentMessages(group)
            case .sent(let group): return .agentSent(group)
            case .quiet(let group): return .agentQuiet(group)
            case .group(let group): return .agentGroup(group)
            case .other(let row): return row
            }
        }
    }

    var askID: String? {
        if case .item(.ask(let id, _, _)) = self { return id }
        return nil
    }

    /// The turn whose prompt this row draws.
    var promptTurnID: String? {
        if case .prompt(let prompt) = self { return prompt.id }
        return nil
    }

    /// The transcript entry whose reply this row draws.
    var replyEntryID: String? {
        if case .item(.reply(let id, _, _)) = self { return id }
        return nil
    }

    /// The row's searchable text before markdown is stripped (`plainSearchText`).
    var searchSource: String {
        switch self {
        case .day, .mark: return ""
        case .prompt(let prompt):
            if let bundle = prompt.attachment {
                return ([bundle.caption] + bundle.files.map(\.name)).joined(separator: "\n")
            }
            return prompt.text
        case .outgoing(let message):
            return ([message.text] + message.files.map(\.name)).joined(separator: "\n")
        case .agentMessages(let group): return group.searchText
        case .agentSent(let group):
            return group.items.flatMap { [$0.to, $0.text ?? ""] }.joined(separator: "\n")
        case .agentQuiet(let group):
            return group.items.flatMap { [$0.message.from, $0.message.text ?? ""] }.joined(separator: "\n")
        case .agentGroup(let group):
            return group.rows.map { part -> String in
                switch part {
                case .messages(let row): return row.searchText
                case .sent(let row): return ChatRow.agentSent(row).searchSource
                case .quiet(let row): return ChatRow.agentQuiet(row).searchSource
                }
            }.joined(separator: "\n")
        case .item(let item):
            switch item {
            case .work(let work):
                return (work.thoughts + work.steps.map { $0.intent + "\n" + ($0.detail ?? "") }).joined(separator: "\n")
            case .reply(_, let reply, _): return reply
            case .summary(_, let text, let tokensBefore, let tokensAfter):
                return TranscriptTokens.summaryLabel(text: text, tokensBefore: tokensBefore, tokensAfter: tokensAfter)
            case .note(_, _, let note): return note.title + "\n" + note.body
            case .job(let job): return job.searchText
            case .team(let team): return team.searchText
            case .plan(_, let items):
                return items.map { [$0.phase, $0.text].compactMap { $0 }.joined(separator: "\n") }.joined(separator: "\n")
            case .ask(_, let ask, _):
                var lines = ask.questions.flatMap { [$0.question] + $0.options } + (ask.answer ?? [])
                if let form = ask.form {
                    lines = [form.intro].compactMap { $0 } + form.fields.flatMap { field in
                        [field.title, field.description].compactMap { $0 } + field.options.map(\.label)
                    } + (ask.formAnswer?.map(\.answer) ?? [])
                }
                return lines.joined(separator: "\n")
            case .turnFailed(_, _, let error): return error ?? ""
            case .topicSuggestion(_, let suggestion): return suggestion.title + "\n" + suggestion.reason
            case .relay(_, let relay): return relay.label + "\n" + relay.text
            }
        }
    }

    /// What search reads of a row: its text as rendered, without markdown syntax.
    static func plainSearchText(_ source: String) -> String {
        guard !source.isEmpty else { return "" }
        let parsed = try? AttributedString(markdown: source,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return parsed.map { String($0.characters) } ?? source
    }
}

/// Each row's plain search text, kept between searches: parsing every row's markdown on
/// every keystroke and refresh is what froze long chats (herdrup#523). A row is parsed
/// again only when its content changes.
private final class ChatSearchTextCache {
    private var entries: [String: (source: String, text: String)] = [:]

    func row(for row: ChatRow) -> TranscriptSearchRow {
        let source = row.searchSource
        if let entry = entries[row.id], entry.source == source {
            return TranscriptSearchRow(id: row.id, text: entry.text)
        }
        let text = ChatRow.plainSearchText(source)
        entries[row.id] = (source, text)
        return TranscriptSearchRow(id: row.id, text: text)
    }
}

/// Where the drawn prompts sit against the top of the screen, for the Up/Down prompt arrows
/// (owner decision 2026-11-06). Rows report their edges as they cross thresholds into
/// `boundaryTracker`; only `anchorState` (`boundary` and `lastJump`) is observable so smooth
/// scrolling never redraws the chat and only the Up/Down arrow overlay refreshes on
/// anchor/boundary transitions.
private final class ChatPromptTops {
    /// Observable anchor state read by `ChatPromptNavigationOverlay`. Updated only on prompt-edge
    /// bucket crossings, drawn-prompt changes, or when a jump anchor is assigned, settled, or
    /// retired.
    @Observable
    final class NavigationAnchorState {
        var boundary: TranscriptPreviousMine.ViewportBoundary?
        var lastJump: TranscriptPreviousMine.LastJump?
    }

    let anchorState = NavigationAnchorState()

    /// The drawn prompt IDs in order and each one's top edge relative to the viewport; derives
    /// the boundary whenever either changes (#1242).
    private var boundaryTracker = TranscriptPreviousMine.BoundaryTracker()
    /// The oldest drawn prompt on screen or below it (and whether it is pinned at viewport top).
    var boundary: TranscriptPreviousMine.ViewportBoundary? { anchorState.boundary }

    /// The drawn prompt rows changed (IDs or order).
    func setDrawnPrompts(_ turnIDs: [String]) {
        boundaryTracker.setDrawnPrompts(turnIDs)
        publishBoundary()
    }

    /// A drawn prompt's edge crossed a bucket (`nil`: forget it until it reports again).
    func reportEdge(_ turnID: String, _ edge: TranscriptPreviousMine.PromptEdge?) {
        boundaryTracker.report(turnID, edge: edge)
        publishBoundary()
    }

    func hasEdge(_ turnID: String) -> Bool { boundaryTracker.edges[turnID] != nil }

    private func publishBoundary() {
        let boundary = boundaryTracker.boundary
        if anchorState.boundary != boundary { anchorState.boundary = boundary }
    }

    /// The turn the prompt arrows last scrolled to, so a tap before the scroll has settled still
    /// steps cleanly from that target. Valid only while the chat stays at the offset the jump
    /// left it at (`TranscriptPreviousMine.LastJump`): a drag, search, Jump to latest or any other
    /// move retires it.
    var lastJump: TranscriptPreviousMine.LastJump? {
        get { anchorState.lastJump }
        set { if anchorState.lastJump != newValue { anchorState.lastJump = newValue } }
    }
    /// Coordinates active prompt jumps and `Up` older-page searches under one monotonic
    /// navigation generation, and suppresses competing tail-follow / top-sentinel paging.
    var jumpCoordinator = ChatPromptJumpCoordinator()
    /// Generation whose `proxy.scrollTo` has already been dispatched, so the display link can
    /// observe bottom-clamped arrival during the glide/settle window without misreading the
    /// pre-jump scroll position.
    var scrollIssuedGeneration: Int?
    /// The latest jump from the moment it was issued (`TranscriptPreviousMine.Settle`).
    var settle = TranscriptPreviousMine.Settle()
    /// Single monotonic navigation generation shared across `Up`, `Down`, history jumps,
    /// `Jump to latest`, Find, reader input, and older-window restores.
    var navigation: Int { jumpCoordinator.generation }

    func isAbove(_ turnID: String) -> Bool {
        boundaryTracker.edges[turnID] == .above
    }

    func isAtOrBelowTop(_ turnID: String) -> Bool {
        guard let edge = boundaryTracker.edges[turnID] else { return false }
        return edge == .atTop || edge == .belowTop
    }
    /// Live Find state, mirrored by reference so async paging continuations never read a stale
    /// `findRequest` captured from an earlier `ChatView` value.
    var finding = false
    /// Puts the chat back in its place after older rows were drawn above it, one at a time.
    var olderRestore = OlderRowsRestore()

    /// The reader moved the chat (a drag, a deceleration, a wheel or trackpad scroll, or a settle
    /// sample that saw it move): the one fail-safe retirement path (#1242). The prompt arrows
    /// search from where they are now, any pending jump or `Up` older-page search stops
    /// immediately (review of #649, F1), and neither an older-page fetch in flight nor a restore
    /// already queued (by a landed page or a settled jump) may scroll back to its old anchor; one
    /// whose rows are drawn shifts the chat by their height instead (`OlderRowsRestore`). A
    /// top-sentinel check the jump deferred waits for `readerTakeoverSettled`.
    func readerInput() {
        let before = navigation
        let hadSettledJump = lastJump != nil
        settle.readerInput()
        lastJump = nil
        scrollIssuedGeneration = nil
        jumpCoordinator.readerInput(hadSettledJump: hadSettledJump)
        olderRestore.readerInput(from: before, to: navigation)
    }

    /// The reader's takeover settled: whether the top sentinel should be paged once now.
    func readerTakeoverSettled(topVisible: Bool, finding: Bool, hasPendingJump: Bool) -> Bool {
        jumpCoordinator.readerTakeoverSettled(
            topSentinelVisible: topVisible,
            finding: finding,
            hasPendingJump: hasPendingJump
        )
    }

    /// Retires any issued prompt jump, in-flight `Up` older-page search, and paging anchor
    /// awaiting data under the shared monotonic generation.
    func cancelNavigation() {
        lastJump = nil
        scrollIssuedGeneration = nil
        jumpCoordinator.cancel()
        olderRestore.cancel()
    }
}

/// A form's review asked to be shown from its top (`AskFormStepper`). Each layout of the card
/// while the review is open puts its top back in view if it went above the screen, until the
/// reader moves the chat (a drag, a deceleration, a wheel or trackpad scroll) or navigates it
/// (search, Jump to latest, the up arrow, Submit). Kept by reference: setting it redraws nothing.
private final class ChatFormReveal {
    var pending = false
}

/// Reports whether a prompt row's top is above the chat's viewport (`space`), when the row is
/// a prompt the up arrow may need; any other row is left as it is. The space starts below the
/// chat's top inset (the page's floating header, the find bar), where `scrollTo(anchor: .top)`
/// puts a row, so a prompt resting under the header is above (measured in #1131: a landed
/// prompt at 0 here sat at the header's foot on screen). Reports only crossings, like the top
/// sentinel, so scrolling does not redraw the chat.
private struct ChatPromptTopProbe: ViewModifier {
    let turnID: String?
    let space: String
    let report: (String, TranscriptPreviousMine.PromptEdge) -> Void

    func body(content: Content) -> some View {
        if let turnID {
            content.onGeometryChange(for: TranscriptPreviousMine.PromptEdge.self) { proxy in
                TranscriptPreviousMine.PromptEdge.classify(minY: Double(proxy.frame(in: .named(space)).minY))
            } action: { edge in
                report(turnID, edge)
            }
        } else {
            content
        }
    }
}

/// Renders the floating Up/Down prompt-navigation arrows from ONE unified
/// `TranscriptPreviousMine.NavigationTargets` snapshot per pass, observing only
/// `ChatPromptTops.NavigationAnchorState` (`boundary` and `lastJump`) so scrolling across prompt
/// edges redraws only these two buttons instead of the chat rows.
private struct ChatPromptNavigationOverlay: View {
    let visible: Bool
    let turns: [TranscriptTurn]
    let hasOlder: Bool
    let honoursOrigin: Bool
    let anchorState: ChatPromptTops.NavigationAnchorState
    let currentOffset: () -> Double?
    let atBottom: Bool
    let findingPreviousMine: Bool
    let reduceMotion: Bool
    let onNext: () -> Void
    let onPrevious: () -> Void

    var body: some View {
        let targets: TranscriptPreviousMine.NavigationTargets? = visible
            ? TranscriptPreviousMine.targets(
                in: turns,
                boundary: anchorState.boundary,
                lastJump: anchorState.lastJump,
                offset: currentOffset(),
                hasOlder: hasOlder,
                honoursOrigin: honoursOrigin
            )
            : nil
        let showsPrevMine = targets.map { findingPreviousMine || $0.previous != .none } ?? false
        let showsNext = targets.map { !atBottom && $0.nextTurnID != nil } ?? false
        ZStack {
            if showsPrevMine || showsNext {
                HStack(spacing: DesignTokens.Space.stackSmall) {
                    Spacer(minLength: 0)
                    if showsNext {
                        JumpToLatestButton(label: "Jump to my next message", identifier: "chat-jump-next-mine",
                                           systemImage: "chevron.down", diameter: 40, action: onNext)
                            .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
                    }
                    if showsPrevMine {
                        JumpToLatestButton(label: "Jump to my previous message", identifier: "chat-jump-previous-mine",
                                           systemImage: "arrow.up", busy: findingPreviousMine, diameter: 40, action: onPrevious)
                            .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
                    }
                }
                .padding(.trailing, 11)
                .padding(.bottom, 5)
                .conversationColumn()
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showsPrevMine)
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showsNext)
    }
}

/// How far the composer covers the chat's bottom: it floats over the rows, growing upward from
/// its resting slot (more lines, its toolbar, attachments) without shrinking the chat, so the
/// rows it covers are not on screen (`PromptLogSeenViewport`). Set by the page that hosts both,
/// which hands the same value to `ChatModel.setComposerCover` as it measures it.
private struct ChatComposerCoverKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var chatComposerCover: CGFloat {
        get { self[ChatComposerCoverKey.self] }
        set { self[ChatComposerCoverKey.self] = newValue }
    }
}

/// Tells how far a part of an open agent group moved what is being read, each time its place
/// changes. SwiftUI hands over the place before as well only from iOS 18 on, so it is kept here,
/// in a class: noting it must not draw the row again.
struct AgentFoldPlaceModifier: ViewModifier {
    private final class Last {
        var place: AgentFoldPlace?
    }

    let place: @Sendable (GeometryProxy) -> AgentFoldPlace
    let moved: @MainActor (Double) -> Void
    @State private var last = Last()

    func body(content: Content) -> some View {
        content.onGeometryChange(for: AgentFoldPlace.self, of: place) { now in
            let before = last.place
            last.place = now
            if let before { moved(now.shift(since: before)) }
        }
    }
}

/// Something the app presents lies over the chat (a sheet, a popover, a full-screen cover, a
/// system picker, a confirmation dialog), so its replies are not seen
/// (`PromptLogChatVisibility`). Each presenter on the page or in the chat reports its own
/// presentation (`coversChat`); the page reads the union. A presenter that goes away takes its
/// report with it.
struct ChatCoveredKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

extension View {
    /// Reports that this view's presentation covers the chat while `presented` (`ChatCoveredKey`),
    /// on top of what its content reports: `preference(key:value:)` would replace the content's
    /// reports (a fenced diagram's viewer under the chat's sheets), so this ORs into them.
    func coversChat(_ presented: Bool) -> some View {
        transformPreference(ChatCoveredKey.self) { $0 = $0 || presented }
    }
}

/// A presentation around the pane covers it, handed down by the views that own it, each ORing
/// its own into what it received: `RootView` (an invite or a pairing code) and then
/// `TerminalHomeView` (the New agent or Gestures sheet, a roster sheet or
/// dialog). The pane reads its own presenters' reports (`ChatCoveredKey`), but no preference
/// reaches it from above.
private struct ChatCoveredAboveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var chatCoveredAbove: Bool {
        get { self[ChatCoveredAboveKey.self] }
        set { self[ChatCoveredAboveKey.self] = newValue }
    }
}

/// The monotonic clock prompt history's reply samples are stamped with and judged against
/// (`PromptLogRowSample.taken`), in seconds.
enum SeenClock {
    static var now: Double { ProcessInfo.processInfo.systemUptime }
}

/// A reply row found exposed: the `ChatModel.turnsRevision` it was laid out at and the composer
/// cover it was found exposed under. Stamped into a `PromptLogRowSample` when it first reports.
private struct ChatRowExposure: Equatable {
    let revision: Int
    let cover: Double
}

extension GeometryProxy {
    /// Whether this view shows in the chat's viewport, between its top inset and the composer.
    func showsInChat(space: String, composerCover: Double) -> Bool {
        // The chat's space starts below its top inset, while the scroll view's
        // bounds run on up under the floating header: the row shows only below
        // that origin. An inset that grows over the row reports it off screen.
        let insetTop = -Double(frame(in: .named(space)).minY)
        guard let visible = bounds(of: .scrollView) else { return false }
        return PromptLogSeenViewport.exposes(
            rowTop: 0, rowBottom: Double(size.height),
            visibleTop: max(Double(visible.minY), insetTop), visibleBottom: Double(visible.maxY),
            composerCover: composerCover)
    }
}

/// Reports whether a reply row shows in the chat's viewport between its top inset (the page's
/// floating header, the find bar) and the composer, for the prompt history's read-once-seen marks
/// (`ChatModel.seenReplies`); any other row is left as it is. The report is the row's exposure,
/// nil off screen, so a later cover outdates it (`PromptLogRowSample.isCurrent`). Reports only
/// changes, so scrolling does not redraw the chat; every transcript or cover change reports each
/// row on screen again; and a row leaving the drawn window reports itself off screen.
private struct ChatReplySeenProbe: ViewModifier {
    let replyID: String?
    let revision: Int
    let space: String
    let report: (String, ChatRowExposure?) -> Void
    @Environment(\.chatComposerCover) private var composerCover

    func body(content: Content) -> some View {
        if let replyID {
            content
                .onGeometryChange(for: ChatRowExposure?.self) { [revision, composerCover] proxy in
                    let cover = Double(composerCover)
                    guard proxy.showsInChat(space: space, composerCover: cover) else { return nil }
                    return ChatRowExposure(revision: revision, cover: cover)
                } action: { exposure in
                    report(replyID, exposure)
                }
                .onDisappear { report(replyID, nil) }
        } else {
            content
        }
    }
}

#if DEBUG
/// For `HERDR_MOCK_PROMPT_LOG=1` UI tests: publishes the logged reply row's global vertical span
/// from plain SwiftUI geometry (`frame(in: .global)`), without touching `ChatReplySeenProbe`,
/// `scrollSpace`, or `PromptLogSeenViewport`.
private struct ChatMockReplyFrameProbe: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content
                .onGeometryChange(for: ChatMockPromptLog.ReplySpan?.self) { proxy in
                    let frame = proxy.frame(in: .global)
                    guard !frame.isEmpty else { return nil }
                    return ChatMockPromptLog.ReplySpan(
                        minY: (Double(frame.minY) * 10).rounded() / 10,
                        maxY: (Double(frame.maxY) * 10).rounded() / 10
                    )
                } action: { span in
                    ChatMockPromptLog.shared.setReplySpan(span)
                }
                .onDisappear { ChatMockPromptLog.shared.setReplySpan(nil) }
        } else {
            content
        }
    }
}
#endif

/// The reply rows on screen (`ChatReplySeenProbe`), each with its sample. Kept by reference: a
/// crossing redraws nothing.
private final class ChatReplyRows {
    var onScreen: [String: PromptLogRowSample] = [:]
}

/// What a search result answers: the query and the transcript it searched.
private struct ChatSearchKey: Equatable {
    let query: String
    let turns: [TranscriptTurn]
    let outgoing: [TranscriptOutgoingMessage]
    let showDetails: Bool

    static let none = ChatSearchKey(query: "", turns: [], outgoing: [], showDetails: false)
}

/// Which rows the chat draws (`ChatView.drawWindow`).
private enum ChatWindow: Equatable {
    /// The newest `ChatView.renderWindow` rows: until the chat lands, and after a reload
    /// that dropped the window's top row.
    case newest
    /// From this row (never a day label) down to the tail.
    case from(String)
}

extension ScenePhase {
    /// Whether a chat may stay mounted. Going to the background, iOS snapshots the scene in
    /// the other orientation and the other appearance, and each snapshot lays the whole tree
    /// out again on the main thread under a 10 s watchdog (0x8BADF00D, "scene-update watchdog
    /// transgression"). A chat is the largest part of that tree, so in the background it is
    /// unmounted: its `ChatModel`, and so the conversation and any open sheet
    /// (`ChatPresentation`), stays, and the chat mounts again at its newest message when the
    /// app comes back.
    var mountsChat: Bool { self != .background }
}

private struct ChatTailClearance: ViewModifier {
    var extraBottom: CGFloat = 0
    @Environment(\.chatComposerCover) private var cover

    func body(content: Content) -> some View {
        // Extra scroll range, not a smaller viewport: keep the current reader's anchor
        // and let the existing tail follower lift the last line above a growing draft.
        content.padding(.bottom, cover + extraBottom)
    }
}

/// The omp Chat view: the conversation read from omp's session file, newest at the bottom,
/// older turns loading as the reader scrolls up (Gram's pattern). Owner and guest share it.
struct ChatView: View {
    let client: HerdrClient
    let model: ChatModel
    let viewer: ChatViewer
    /// The pane id to follow events for (owner); nil for a guest, who polls.
    let eventsPaneID: String?
    /// The chat is the front, visible view: it loads the conversation (and older pages)
    /// whenever it is, live or not.
    let isActive: Bool
    /// The agent can change the conversation (an owner's agent, a guest's running share):
    /// the chat keeps itself current by events and polling. Otherwise (a paused share) it
    /// loads what the session file holds once, as it comes on screen.
    let live: Bool
    /// The agent's status as the page knows it: a change prompts a refresh.
    let agentStatus: String?
    /// The agent's hibernation / wake lifecycle (sleeping, waking, wakeFailed, or awake).
    var wakePhase: AgentWakePhase = .awake
    /// Called when the user taps Wake or Retry on the inline sleeping note.
    var onWake: (() -> Void)? = nil
    /// The pane's agent harness (`"omp"`, `"agy"`, etc.), used as a fallback prefix for the
    /// model footer when an older herdr does not yet include `model.harness`.
    var agentKind: String? = nil
    /// This agent's own name (used for `<agent> replied` / `<agent> to <role>` headers).
    var agentName: String? = nil
    /// The page's ground, for the top fade.
    let ground: Color
    let onOpenTerminal: () -> Void
    var findRequest: FindRequest? = nil
    /// `(index, total, capped)`: `capped` when the matches stop at `TranscriptSearch.matchCap`.
    var onFindResult: (Int, Int, Bool) -> Void = { _, _, _ in }
    /// Opens one of the agent's topics by id (the page switches to Topics with it open): a
    /// suggestion's Start and its "Continued in topic" line. Nil where no topic can be opened.
    var onOpenTopic: ((String) -> Void)? = nil
    /// The host reads which replies are on screen (`ChatModel.seenReplies`, prompt history's
    /// read once seen): only then do reply rows measure themselves. Other chats (a guest's, a
    /// topic's, a subagent's) have no reader for it and do no per-row geometry work.
    var reportsSeenReplies = false
    /// The height of the page's header floating over the chat (the owner's pane): the rows
    /// start below it and scroll on up under its glass; the find bar and the top overlays
    /// sit below it. 0 where nothing floats over the chat.
    var topInset: CGFloat = 0
    var onOpenFile: ((String) -> Void)? = nil
    /// Host advertised `guest_tools`: guests may open subagent/review conversations and CI
    /// check details/links on the granted pane. False on older hosts.
    var guestTools: Bool = false
    var onSignIn: (ChatSignInAction) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatComposerCover) private var composerCover
    @AppStorage(ChatTextSize.storageKey) private var chatFontSize = ChatTextSize.defaultPoints
    @AppStorage(ChatPreference.showDetailsKey) private var showDetails = ChatPreference.defaultShowDetails
    @AppStorage(ChatPreference.foldAgentMessagesKey) private var foldAgentMessages = ChatPreference.defaultFoldAgentMessages
    private var textScale: CGFloat { CGFloat(chatFontSize / ChatTextSize.defaultPoints) }
    @State private var expanded: Set<String> = []
    @State private var inlinePage = InlinePageController()
    @State private var statusBoardOpen = false
    @State private var chatHeight: CGFloat = 0
    @State private var statusLineHeight: CGFloat = 44
    /// The status line with its open board, as measured: opaque over the rows behind it.
    @State private var statusCover: CGFloat = 0
    @State private var atBottom = true
    @State private var followingLatest = true
    @State private var userScrolling = false
    @State private var scrollPosition = ChatScrollPosition()
    /// Where the selected search result sits, reported by its row (`ChatSearchResults`).
    @State private var searchReveal = ChatSearchReveal()
    /// The first scroll to the newest turn has landed: until then the top of the list is
    /// on screen for a moment and must not fetch older pages.
    @State private var landed = false
    /// What the landing task waits on: the first page loaded and Find shut.
    private struct LandingTrigger: Hashable { let loaded: Bool; let finding: Bool }
    /// What decides the drawn prompt rows: the rows themselves and the render window.
    private struct DrawnPromptsKey: Equatable { let rows: Int; let window: ChatWindow }
    /// The top of the list is within reach (40 pt) of the viewport's top.
    @State private var topVisible = false
    @State private var selectedSearchHit: String?
    /// The hits for `searchKey`, kept until the term or the transcript changes.
    @State private var searchResult = TranscriptSearchResult.empty
    @State private var searchKey = ChatSearchKey.none
    @State private var searchTexts = ChatSearchTextCache()
    /// Which drawn prompts sit above the viewport, as their rows report it (the up arrow).
    @State private var promptTops = ChatPromptTops()
    /// The reply rows on screen, as their rows report it (`ChatModel.seenReplies`).
    @State private var replyRows = ChatReplyRows()
    /// A form's review waiting to be shown from its top (`revealFormTop`).
    @State private var formReveal = ChatFormReveal()
    /// The up arrow is loading older pages to find the owner's previous message.
    @State private var findingPreviousMine = false
    /// The host keeps turn origins (`turn_origin`): the up arrow skips turns marked "other".
    @State private var honoursTurnOrigin = false
    /// Row briefly ringed in `Palette.brand` on jump arrival (up-arrow jump or search hit).
    @State private var highlightedRowID: String?
    @State private var highlightClearTask: Task<Void, Never>?
    /// Coordinates holding the chat still while an agent message bubble or fold opens or closes.
    @State private var bubbleResizeGeneration: UInt64 = 0
    @State private var bubbleResizeSettleTask: Task<Void, Never>?
    @State private var foldScrollHold = AgentFoldScrollHold()

    /// Which rows are drawn (`drawnStart`): the newest `renderWindow` until the chat lands,
    /// then from a fixed row down, so rows arriving at the tail never push out the top of
    /// what the reader sees. Reaching the top reveals another window before any fetch.
    /// While the chat follows its tail the top slides down again (`slideWindowToTail`): the
    /// rows are an eager stack, so a window that only grew made every relayout lay out every
    /// row an agent had written since the chat opened, hours of them.
    @State private var drawWindow = ChatWindow.newest

    /// Rows drawn at first and revealed per arrival at the top: a few screens, cheap to lay
    /// out. Every loaded row stays searchable; a hit above the window widens it.
    static var renderWindow: Int {
        #if DEBUG
        if let override = UITestConfig.environment["HERDR_CHAT_RENDER_WINDOW"].flatMap(Int.init),
           override > 0 { return override }
        #endif
        return 40
    }

    /// Following the tail, the drawn window may grow to this many rows before it slides back
    /// to the newest `renderWindow`.
    static var followedWindowCap: Int { renderWindow * 2 }

    /// How long typing must pause before the term is searched.
    private static let typingPause: Duration = .milliseconds(180)
    /// Result excerpts drawn on each side of the selected match.
    private static let renderedSearchNeighbours = 10

    /// What the search should answer now. Without a term the transcript is left out, so
    /// refreshes while the find bar is closed start no search work.
    private var liveSearchKey: ChatSearchKey {
        let query = findRequest?.term ?? ""
        return query.isEmpty ? .none : ChatSearchKey(query: query, turns: model.turns, outgoing: model.outgoing, showDetails: showDetails)
    }

    /// The hits whose excerpts are drawn: the selected match, its neighbours, and the first
    /// and last (where Next and Previous wrap to), so a one-letter term does not lay out
    /// hundreds of results at once.
    private var renderedSearchHits: [TranscriptSearchHit] {
        let hits = searchResult.hits
        guard !(findRequest?.term ?? "").isEmpty, !hits.isEmpty else { return [] }
        let selected = hits.firstIndex { $0.id == selectedSearchHit } ?? 0
        let lower = max(0, selected - Self.renderedSearchNeighbours)
        let upper = min(hits.count, selected + Self.renderedSearchNeighbours + 1)
        var shown = Array(hits[lower..<upper])
        if lower > 0 { shown.insert(hits[0], at: 0) }
        if upper < hits.count { shown.append(hits[hits.count - 1]) }
        return shown
    }

    /// Brings the hits up to date with the term and the transcript (searching again only
    /// when one of them changed), then selects a match and reports the count.
    private func updateSearch(_ proxy: ScrollViewProxy, step: Bool = false, reveal: Bool = false) {
        let key = liveSearchKey
        if key != searchKey {
            if key.query != searchKey.query { selectedSearchHit = nil }
            searchKey = key
            searchResult = key.query.isEmpty ? .empty
                : TranscriptSearch.search(model.rows.lazy.map { searchTexts.row(for: $0) }, query: key.query)
        }
        let hits = searchResult.hits
        guard !hits.isEmpty else {
            selectedSearchHit = nil
            onFindResult(0, 0, false)
            return
        }
        let current = hits.firstIndex { $0.id == selectedSearchHit }
        let index: Int
        if step, let current {
            index = (current + (findRequest?.direction == .backward ? hits.count - 1 : 1)) % hits.count
        } else {
            index = current ?? 0
        }
        let hit = hits[index]
        let moved = selectedSearchHit != hit.id
        selectedSearchHit = hit.id
        onFindResult(index + 1, hits.count, searchResult.capped)
        atBottom = false
        followingLatest = false
        var widened = false
        if let position = model.rowIndex[hit.rowID] {
            if position < drawnStart {
                drawWindow = windowStarting(at: position)
                widened = true
            }
            if case .item(.work(let work)) = model.rows[position] {
                expanded.insert("w:" + work.id)
                expanded.insert("t:" + work.id)
                expanded.insert("s:" + work.id)
                for item in work.steps { expanded.insert("d:" + item.id) }
            } else if case .agentGroup(let group) = model.rows[position], !group.isOpen(in: expanded) {
                group.setOpen(true, in: &expanded)
            } else if case .agentQuiet(let group) = model.rows[position], !group.isOpen(in: expanded) {
                group.toggleOpen(in: &expanded)
            } else if case .item(.job(let job)) = model.rows[position],
                      !job.isFoldOpen(in: expanded),
                      job.foldedContainsMatch(query: key.query) {
                job.setFoldOpen(true, in: &expanded)
            } else if case .item(.team(let team)) = model.rows[position] {
                team.openMatches(query: key.query, in: &expanded, plain: ChatRow.plainSearchText)
            }
        }
        guard moved || step || reveal || widened else { return }
        Task { @MainActor in
            await Task.yield()
            // Rows just drawn above the window are laid out before the scroll can find them.
            if widened { try? await Task.sleep(nanoseconds: 30_000_000) }
            // Centre the result by moving the scroll view itself: on iOS 27 `scrollTo` on the
            // result's id, inside its row, leaves the chat where it was. The result reports
            // its frame once laid out; a second pass corrects a frame taken before rows above
            // it (a widened window, an older page) had settled.
            var revealed = false
            for _ in 0..<12 {
                guard selectedSearchHit == hit.id, findRequest != nil else { return }
                if let frame = searchReveal.frame(of: hit.id), scrollPosition.reveal(frame) {
                    if revealed {
                        pulseArrival(rowID: hit.rowID)
                        return
                    }
                    revealed = true
                    pulseArrival(rowID: hit.rowID)
                    try? await Task.sleep(nanoseconds: 120_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: 30_000_000)
                }
            }
            guard !revealed, selectedSearchHit == hit.id, findRequest != nil else { return }
            proxy.scrollTo("search:" + hit.id, anchor: .center)
            pulseArrival(rowID: hit.rowID)
        }
    }

    nonisolated static let scrollSpace = "chat-scroll"

    var body: some View {
        // Only values the body reads anyway: tracing another would itself cause redraws.
        let _ = HangWatch.trace("chat", id: "\(ObjectIdentifier(model).hashValue)", [
            "rows": model.rowsRevision, "turns": model.turnsRevision, "expanded": expanded.count,
            "atBottom": atBottom,
            "landed": landed, "window": String(describing: drawWindow)])
        let hits = renderedSearchHits
        ScrollViewReader { proxy in
            transcriptScroll(proxy, hits: hits)
        }
        .environment(\.chatLinksFiles, onOpenFile != nil)
        .environment(\.openURL, OpenURLAction { [onOpenFile] url in
            if ChatFileLinks.isInternalURL(url) {
                if let path = ChatFileLinks.filePath(from: url) { onOpenFile?(path) }
                return .handled
            }
            // iOS opens no path without a scheme: the app shows the file or says why not.
            guard let onOpenFile, let path = ChatFileLinks.linkedPath(url.absoluteString) else { return .systemAction }
            onOpenFile(path)
            return .handled
        })
        .overlay(alignment: .topLeading) { copyProbe }
        .background(ground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-view")
        .accessibilityValue("turns=\(model.turns.count)")
        .onDisappear {
            model.noteLeft()
            inlinePage.hide()
            cancelPromptNavigation(clearPending: false)
            highlightClearTask?.cancel()
            highlightClearTask = nil
            if reportsSeenReplies { model.setSeenReplies([:]) }
            #if DEBUG
            SnapshotStress.noteDrawn(model, rows: 0)
            #endif
        }
        .overlay(alignment: .top) { refreshFailureNotice.padding(.top, topInset) }
        .onChange(of: landed) { _, _ in if reportsSeenReplies { publishSeenReplies() } }
        .onChange(of: isActive) { _, active in
            if !active { inlinePage.hide() }
            if reportsSeenReplies { publishSeenReplies() }
        }
        .task(id: [isActive, live]) {
            guard isActive else {
                model.noteLeft()
                return
            }
            model.noteVisible()
            if live {
                await model.follow(client: client, paneID: eventsPaneID)
            } else {
                await model.refresh(client: client)
            }
        }
        .onChange(of: agentStatus) { _, _ in
            guard isActive else { return }
            Task { await model.refresh(client: client) }
        }
        .task(id: offersPreviousMine) {
            guard offersPreviousMine else { return }
            honoursTurnOrigin = await client.advertisesTurnOrigin()
        }
        .task(id: isActive) {
            guard isActive else { return }
            await model.probeFormSupport(client: client)
            await model.probeImageSupport(client: client)
            await model.probeGitmootMessageShowSupport(client: client, isGuest: viewer.isGuest)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatHeight = $0 }
        .onChange(of: statusLine == nil) { _, hidden in
            if hidden, statusBoardOpen { statusBoardOpen = false }
            if hidden { setStatusCover(0) }
        }
        .onAppear {
            model.setStatusCover(Double(statusCover))
            model.setShowDetails(showDetails)
            model.setFoldAgentMessages(foldAgentMessages)
            syncOpenGroups()
        }
        .onChange(of: showDetails) { _, value in
            model.setShowDetails(value)
        }
        .onChange(of: foldAgentMessages) { _, folded in
            model.setFoldAgentMessages(folded)
        }
        .onChange(of: model.rowsRevision) { _, _ in
            syncOpenGroups()
            pruneInlinePageIfMissing()
        }
        .onChange(of: drawWindow) { _, _ in
            pruneInlinePageIfMissing()
        }
        .environment(\.chatTextScale, textScale)
        .environment(\.chatSearchQuery, findRequest?.term ?? "")
        .environment(\.chatSearchReveal, searchReveal)
    }

    private var resolvedAgentName: String {
        let trimmed = (agentName ?? model.agentName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Agent" : trimmed
    }

    private var statusLine: ChatStatusLine? {
        ChatStatusLine.make(ChatStatusFacts(
            working: live && (agentStatus == "working" || model.working != nil),
            asking: model.hasPendingAsk,
            plan: model.currentPlan,
            agents: model.subagents,
            reviews: model.reviews,
            checks: model.ciChecks
        ))
    }

    private func transcriptScroll(_ proxy: ScrollViewProxy, hits: [TranscriptSearchHit]) -> some View {
        let activeStatus = statusLine
        let statusLift: CGFloat = activeStatus != nil ? statusLineHeight : 0
        return ScrollView {
            transcriptColumn(proxy, hits: hits)
                .environment(\.chatComposerCover, composerCover + statusCover)
                .environment(\.chatReading, ChatReading(
                    isActive: isActive, top: Double(topInset), isScrolling: { userScrolling }, moved: readTextMoved))
                .modifier(ChatTailClearance(extraBottom: statusLift))
        }
        .coordinateSpace(name: Self.scrollSpace)
        .scrollDismissesKeyboard(.interactively)
        // Under a floating header the rows begin below it and scroll on up under its glass: a
        // clear spacer of its height in the top safe area, with the find scope bar below it.
        // ONE inset for both, never contentMargins for the header beside a safe-area bar for
        // find: switching between the two as find closed left the found row under the header.
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: topInset).allowsHitTesting(false)
                if findRequest != nil {
                    searchScope(proxy).padding(.horizontal, 16).padding(.vertical, 8).background(ground)
                }
            }
        }
        // The top fade, where no header floats over the chat; a floating header brings its own.
        .overlay(alignment: .top) {
            if topInset == 0 {
                LinearGradient(colors: [ground, ground.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 26)
                    .allowsHitTesting(false)
            }
        }
        // Fades rows into the composer only while there are rows under it: at the tail the
        // last line sits clear of the composer, with nothing to fade.
        .overlay(alignment: .bottom) {
            ZStack {
                if !atBottom {
                    ChatComposerFade(ground: ground)
                        .transition(AppMotion.opacityTransition)
                }
            }
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: atBottom)
        }
        .overlay(alignment: .bottom) {
            let showsJumpLatest = landed && findRequest == nil && !atBottom && !statusBoardOpen
            ZStack {
                if showsJumpLatest {
                    JumpToLatestButton(label: "Jump to latest message", identifier: "chat-jump-latest") {
                        cancelPromptNavigation()
                        formReveal.pending = false
                        scrollPosition.animateToLatest()
                        followingLatest = true
                    }
                    .padding(.bottom, 16 + statusLift)
                    .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showsJumpLatest)
        }
        .overlay {
            ZStack {
                if !model.loaded {
                    ChatSkeleton()
                        .transition(AppMotion.opacityTransition)
                        .accessibilityIdentifier("chat-loading")
                } else if showsSleepingFallback {
                    sleepingFallback
                        .transition(AppMotion.opacityTransition)
                } else if model.isBlank, model.failure == nil, wakePhase.isAwake {
                    Text("No messages yet").font(Typography.app(14 * textScale)).foregroundStyle(Palette.textFaint)
                        .transition(AppMotion.opacityTransition)
                }
            }
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: model.loaded)
        }
        // The kept page from the last launch is on screen until the first refresh lands.
        .overlay(alignment: .top) {
            CachedContentBadge.shown(model.showingCached, identifier: "chat-updating")
                .padding(.top, topInset)
        }
        // The resizer's width is the chat's whole width: the most the column can take.
        .conversationColumnResizer(.chat)
        // The up arrow sits in the bottom-right corner, clear of the reading column (owner chose
        // proposal C, 2026-11-07): a 40 pt circle whose right edge lines up with the composer's,
        // 12 pt above it. Its 44 pt tap box is 2 pt larger each side, hence 11 and 5. In the
        // composer's column (no readable cap, as there), so it stays over the composer on a
        // narrowed iPad column; and over the resizer, whose 44 pt edge band it overlaps, so a tap
        // on the arrow jumps rather than starting a resize (review 18e5a606c8b8d005 F1).
        .overlay(alignment: .bottom) {
            ChatPromptNavigationOverlay(
                visible: landed && findRequest == nil && offersPreviousMine && !statusBoardOpen,
                turns: model.turns,
                hasOlder: model.hasOlder,
                honoursOrigin: honoursTurnOrigin,
                anchorState: promptTops.anchorState,
                currentOffset: { scrollPosition.offset.map(Double.init) },
                atBottom: atBottom,
                findingPreviousMine: findingPreviousMine,
                reduceMotion: reduceMotion,
                onNext: { jumpToNextMine(proxy) },
                onPrevious: { jumpToPreviousMine(proxy) }
            )
            .padding(.bottom, statusLift)
        }
        .overlay(alignment: .bottom) {
            if let activeStatus {
                statusOverlay(activeStatus)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { setStatusCover($0) }
                    .padding(.bottom, composerCover)
            }
        }
        // Land once loaded and Find is shut. Keyed on both: a ChatView remounted after
        // `.background` (`ScenePhase.mountsChat`) with Find still open starts unlanded, and
        // only closing Find (not `model.loaded`) can let it land; the guard keeps it a no-op
        // once landed. Shared by the owner and guest panes.
        .task(id: LandingTrigger(loaded: model.loaded, finding: findRequest != nil)) {
            guard model.loaded, !landed, findRequest == nil else { return }
            if let jumpTurnID = model.consumePendingPromptJump() {
                landed = true
                drawWindow = windowStarting(at: drawnStart)
                if let prepared = preparePromptJump(jumpTurnID) {
                    await finishPromptJump(prepared, proxy)
                }
                return
            }
            for _ in 0..<8 {
                if model.pendingPromptJumpTurnID != nil || promptTops.jumpCoordinator.suppressesTailFollow {
                    break
                }
                scrollPosition.jumpToLatest()
                try? await Task.sleep(nanoseconds: 60_000_000)
                if scrollPosition.isAtBottom { break }
            }
            landed = true
            drawWindow = windowStarting(at: drawnStart)
            if let jumpTurnID = model.consumePendingPromptJump() {
                if let prepared = preparePromptJump(jumpTurnID) {
                    await finishPromptJump(prepared, proxy)
                }
            }
        }
        .onChange(of: model.promptJumpToken) { _, _ in
            guard landed, let jumpTurnID = model.consumePendingPromptJump() else { return }
            startPromptJump(jumpTurnID, proxy)
        }
        .onChange(of: model.rowCount) { _, _ in slideWindowToTail() }
        .onChange(of: DrawnPromptsKey(rows: model.rowsRevision, window: drawWindow), initial: true) { _, _ in
            refreshDrawnPrompts()
        }
        // One search update per change: a new term (once typing pauses), a step (Next or
        // Previous), or a new transcript under the same term.
        .task(id: findRequest?.term ?? "") {
            guard liveSearchKey != searchKey else { return }
            if !(findRequest?.term ?? "").isEmpty {
                do { try await Task.sleep(for: Self.typingPause) } catch { return }
                guard liveSearchKey != searchKey else { return }
            }
            updateSearch(proxy)
        }
        .onChange(of: findRequest) { old, new in
            guard old?.term == new?.term, old?.generation != new?.generation else { return }
            updateSearch(proxy, step: true)
        }
        .onChange(of: liveSearchKey) { old, new in
            guard old.query == new.query else { return }
            updateSearch(proxy)
        }
        .onAppear {
            promptTops.finding = findRequest != nil
            model.setArrivalTracking(landed && isActive)
        }
        .onDisappear {
            model.setArrivalTracking(false)
            bubbleResizeSettleTask?.cancel()
            bubbleResizeSettleTask = nil
        }
        .onChange(of: landed) { _, _ in
            model.setArrivalTracking(landed && isActive)
        }
        .onChange(of: isActive) { _, _ in
            model.setArrivalTracking(landed && isActive)
        }
        // Search moves the chat on its own: retire any in-flight jump or paging anchor first,
        // then (when Find closes with the top sentinel still visible) reveal any history loaded
        // while Find suppressed paging — in one handler, in that order. When Find closes as part
        // of launching a history prompt jump, do not cancel that jump.
        .onChange(of: findRequest != nil) { _, finding in
            promptTops.finding = finding
            if finding {
                cancelPromptNavigation(clearPending: true)
            } else if !promptTops.jumpCoordinator.isJumping && model.pendingPromptJumpTurnID == nil {
                cancelPromptNavigation(clearPending: false)
            }
            formReveal.pending = false
            guard !finding else { return }
            // Every hit Find showed switched the tail follow off (`updateSearch`): the scroll
            // samples switch it on again if the chat is, or settles, at its bottom.
            promptTops.jumpCoordinator.findClosed()
            if topVisible { showOlder(proxy) }
        }
    }

    /// A send's new bubble enters on `ChatSendMotion`; every other row keeps SwiftUI's
    /// default fade (and is not animated at all unless its change is).
    private func rowTransition(_ row: ChatRow) -> AnyTransition {
        guard case .outgoing = row else { return .opacity }
        return ChatSendMotion.bubbleTransition(reduceMotion: reduceMotion)
    }

    private func transcriptColumn(_ proxy: ScrollViewProxy, hits: [TranscriptSearchHit]) -> some View {
        let hitsByRow = Dictionary(grouping: hits, by: \.rowID)
        let actions = rowActions
        let probesPrompts = offersPreviousMine
        let start = drawnStart
        // The revision of the turns these rows are drawn from (`ChatModel.sync` bumps it with
        // them); nil when no host reads the reply rows on screen, so no row measures itself.
        let seenRevision = reportsSeenReplies ? model.turnsRevision : nil
        #if DEBUG
        SnapshotStress.noteDrawn(model, rows: model.rows.count - start)
        #endif
        let drawnRows: [ChatRow] = {
            guard start < model.rows.count else { return [] }
            var slice = Array(model.rows[start...])
            if case .agentMessages(let first) = slice.first, first.goesOn {
                slice[0] = .agentMessages(first.namingSender())
            }
            return slice
        }()
        let commandCards = model.commands.cards.isEmpty ? [:] : model.commands.cards(below: model.rowIDs)
        return VStack(alignment: .leading, spacing: 10) {
            topSentinel(proxy)
            if start == 0, let cards = commandCards[""] {
                ChatCommandCards(cards: cards, onOpenTerminal: onOpenTerminal) { onSignIn(.changeModel) }
            }
            ForEach(drawnRows) { row in
                chatRow(row, hits: hitsByRow[row.id] ?? [], actions: actions)
                    .equatable()
                    .modifier(ChatPromptTopProbe(turnID: probesPrompts ? row.promptTurnID : nil,
                                                 space: Self.scrollSpace) { id, edge in
                        promptTopChanged(id, edge: edge)
                    })
                    .modifier(ChatReplySeenProbe(replyID: seenRevision == nil ? nil : row.replyEntryID,
                                                 revision: seenRevision ?? 0, space: Self.scrollSpace) { id, exposure in
                        replySeenChanged(id, exposure: exposure)
                    })
                    #if DEBUG
                    .modifier(ChatMockReplyFrameProbe(active: ChatMockPromptLog.enabled
                                                      && row.replyEntryID == ChatMockPromptLog.replyEntryID))
                    #endif
                    .id(row.id)
                    .transition(rowTransition(row))
                if let cards = commandCards[row.id] {
                    ChatCommandCards(cards: cards, onOpenTerminal: onOpenTerminal) { onSignIn(.changeModel) }
                }
            }
            if model.signIn.hasBubbles {
                ChatWaitingMessages(model: model.signIn, chatIsEmpty: model.rows.isEmpty,
                                    onAction: onSignIn)
            }
            sessionFooter
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
        // The column is exactly the chosen width (or the chat's, if narrower) whatever its
        // rows, and the composer under it lines up. Laid out by the shared column, which reads
        // the width itself: a drag never re-runs this body, so it never re-renders the rows.
        // UI tests measure it as `chat-column`.
        .conversationColumn(cap: ChatStyle.columnWidth, probe: "chat-column")
        .background {
            ScrollActivityObserver(isEnabled: isActive, onChange: { scrolling in
                // A tap tracks too. Only an actual drag/deceleration may cancel
                // follow intent; otherwise the jump button cancels its own request.
                guard !scrolling, userScrolling else { return }
                userScrolling = false
                followingLatest = promptTops.jumpCoordinator.allowsDecelerationTailReengage(
                    isAtBottom: scrollPosition.isAtBottom,
                    finding: findRequest != nil,
                    hasPendingJump: model.pendingPromptJumpTurnID != nil
                )
                handleReaderTakeoverSettled(proxy)
            }, onSample: { view in
                scrollPosition.view = view
                if view.isDragging || view.isDecelerating {
                    if !userScrolling { userScrolling = true }
                    if followingLatest { followingLatest = false }
                }
                // The reader moved the chat: the prompt arrows search from where they are now,
                // and a form's review stays where they put it.
                if view.isDragging || view.isDecelerating {
                    handleReaderScrollInput()
                } else if case .jumping(let turnID, let landedAtBottom, _) = promptTops.jumpCoordinator.operation,
                          !landedAtBottom,
                          promptTops.scrollIssuedGeneration == promptTops.navigation,
                          promptTops.isAtOrBelowTop(turnID),
                          scrollPosition.isAtBottom {
                    // Observe bottom-clamped arrival on an issued jump during its glide/settle
                    // window so live output arriving before settle finishes still restores tail-follow.
                    promptTops.jumpCoordinator.noteJumpLandedAtBottom(generation: promptTops.navigation)
                }
                if promptTops.jumpCoordinator.resumesTailFollowAfterFind(
                    isAtBottom: scrollPosition.isAtBottom,
                    finding: findRequest != nil,
                    hasPendingJump: model.pendingPromptJumpTurnID != nil
                ) {
                    followingLatest = true
                }
                if promptTops.jumpCoordinator.allowsAutoTailFollow(
                    loaded: model.loaded,
                    followingLatest: followingLatest,
                    finding: findRequest != nil,
                    userInteracting: view.isTracking || view.isDragging || view.isDecelerating,
                    hasPendingJump: model.pendingPromptJumpTurnID != nil
                ) {
                    // Just after a send or arrival the tail springs with the new row; otherwise it jumps.
                    if (model.sendIsLanding || model.arrivalIsLanding), ChatSendMotion.scrollGlides(reduceMotion: reduceMotion) {
                        scrollPosition.glideToLatest()
                    } else {
                        scrollPosition.jumpToLatest()
                    }
                }
                let bottom = scrollPosition.isAtBottom
                if atBottom != bottom { atBottom = bottom }
            }, onScrollInput: {
                // A Mac wheel or trackpad: none of the flags above (see `onScrollInput`).
                if followingLatest { followingLatest = false }
                handleReaderScrollInput()
            }, onScrollInputEnded: {
                followingLatest = promptTops.jumpCoordinator.allowsDecelerationTailReengage(
                    isAtBottom: scrollPosition.isAtBottom,
                    finding: findRequest != nil,
                    hasPendingJump: model.pendingPromptJumpTurnID != nil
                )
                handleReaderTakeoverSettled(proxy)
            })
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func searchScope(_ proxy: ScrollViewProxy) -> some View {
        if findRequest != nil {
            HStack {
                Text("Searching loaded history").font(Typography.app(12 * textScale))
                Spacer()
                if model.hasOlder {
                    Button("Load older") {
                        Task {
                            await model.loadOlder(client: client)
                            if promptTops.finding {
                                updateSearch(proxy, reveal: true)
                            } else {
                                revealStrandedOlder(proxy)
                            }
                        }
                    }
                    .disabled(model.loadingOlder)
                }
            }
            .accessibilityIdentifier("chat-search-scope")
        }
    }

    @ViewBuilder private var sessionFooter: some View {
        if live, model.failure == nil {
            if let compacting = model.compacting {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                    let elapsed = compacting.sinceMs > 0 && nowMs > compacting.sinceMs
                        ? TranscriptDuration.format(ms: nowMs - compacting.sinceMs) : nil
                    let label = elapsed.map { "Compacting context… · \($0)" } ?? "Compacting context…"
                    ChatWorkingDots(intent: label, accessibilityID: "chat-compacting", accessibilityPrefix: nil)
                }
            } else if (agentStatus == "working" || model.working != nil), !hidesWorkingFooter {
                ChatWorkingDots(intent: workingFooterIntent)
            }
        }
        recapDivider
        if let sessionModel = model.sessionModel {
            Text(sessionModel.label(harness: agentKind))
                .font(Typography.machine(11.5 * textScale))
                .foregroundStyle(Palette.textFaint)
                .padding(.leading, 4).padding(.vertical, 4)
                .accessibilityLabel(sessionModel.accessibilityLabel(harness: agentKind))
                .accessibilityIdentifier("chat-model")
        }
        if let failure = model.failure {
            Text(failure).font(Typography.app(13 * textScale)).foregroundStyle(Palette.textFaint)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("chat-failure")
        }
        if !wakePhase.isAwake, !showsSleepingFallback {
            sleepingNote
        }
    }

    private var showsSleepingFallback: Bool {
        !wakePhase.isAwake && model.rows.isEmpty && model.unsupported
    }

    /// Suppresses the tail working dots when the final row (ignoring trailing sent-only agent
    /// rows) is already a live work row showing the active step, so a running step shows once.
    private var hidesWorkingFooter: Bool {
        let trailingRow = model.rows.last { row in
            switch row {
            case .agentSent:
                return false
            case .agentGroup(let group):
                return !group.isSentOnly
            default:
                return true
            }
        }
        let lastWork: TranscriptWork?
        if case .item(.work(let work)) = trailingRow {
            lastWork = work
        } else {
            lastWork = nil
        }
        return ActivityWords.shouldHideWorkingFooter(
            lastWork: lastWork,
            live: live,
            showDetails: showDetails,
            workingIntent: model.working?.intent,
            hasTrailingRows: false
        )
    }

    private var workingFooterIntent: String? {
        if showDetails {
            return model.working?.intent
        }
        // A step above the last reply already shows this sentence: then only "Working".
        guard let working = model.working, !(live && model.rows.contains(where: \.hasRunningStep)) else { return nil }
        return ActivityWords.liveStepLabel(tool: working.tool, hasThoughts: false, intent: working.intent)
    }

    /// Inline sleeping / waking / wake-failed note below the chat history (neutral card,
    /// single small dot or spinner, Wake / Retry action).
    @ViewBuilder private var sleepingNote: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        HStack(spacing: DesignTokens.Space.stackLarge) {
            switch wakePhase {
            case .awake:
                EmptyView()
            case .sleeping(let since):
                StatusDot(.idle)
                Text(AgentHibernation.chatNote(sinceUnixMs: since))
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-sleeping-note")
                Spacer(minLength: DesignTokens.Space.stackSmall)
                if let onWake {
                    Button("Wake", action: onWake)
                        .buttonStyle(.capsule(.text, .compact))
                        .accessibilityIdentifier("chat-wake-button")
                }
            case .waking:
                Spinner(diameter: 12, lineWidth: 1.5).foregroundStyle(Palette.textDim)
                Text("Waking…")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale))
                    .foregroundStyle(Palette.textDim)
                    .accessibilityIdentifier("chat-waking-note")
                Spacer(minLength: 0)
            case .wakeFailed(_, let error, _):
                StatusDot(.died)
                Text(AgentHibernation.wakeFailedMessage(error: error))
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-wake-failed-note")
                Spacer(minLength: DesignTokens.Space.stackSmall)
                if let onWake {
                    Button("Retry", action: onWake)
                        .buttonStyle(.capsule(.text, .compact))
                        .accessibilityIdentifier("chat-wake-retry-button")
                }
            }
        }
        .padding(.leading, DesignTokens.Space.rowTrail)
        .padding(.trailing, onWake == nil ? DesignTokens.Space.rowTrail : DesignTokens.Space.stackSmall)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .background(shape.fill(Palette.surface))
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .padding(.top, DesignTokens.Space.stackSmall)
    }

    /// Clean degradation when an older server refuses `agent.transcript` while the agent is
    /// hibernated: clear Sleeping state with Wake / Retry rather than a blank or dead screen.
    private var sleepingFallback: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
        return VStack(spacing: DesignTokens.Space.stackLarge) {
            HStack(spacing: DesignTokens.Space.stackSmall) {
                switch wakePhase {
                case .waking:
                    Spinner(diameter: 12, lineWidth: 1.5).foregroundStyle(Palette.textDim)
                    Text("Waking…")
                        .font(Typography.app(DesignTokens.Text.RowName.size * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                        .accessibilityIdentifier("chat-waking-note")
                case .wakeFailed:
                    StatusDot(.died)
                    Text("Wake failed")
                        .font(Typography.app(DesignTokens.Text.RowName.size * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                case .sleeping(let since):
                    StatusDot(.idle)
                    Text(AgentHibernation.headerLabel(sinceUnixMs: since))
                        .font(Typography.app(DesignTokens.Text.RowName.size * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                case .awake:
                    EmptyView()
                }
            }
            switch wakePhase {
            case .sleeping(let since):
                Text("\(AgentHibernation.chatNote(sinceUnixMs: since)) History will load once awake.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-sleeping-note")
                if let onWake {
                    Button("Wake", action: onWake)
                        .buttonStyle(.capsule(.secondary, .compact))
                        .accessibilityIdentifier("chat-wake-button")
                }
            case .wakeFailed(_, let error, _):
                Text(AgentHibernation.wakeFailedMessage(error: error))
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale))
                    .foregroundStyle(Palette.textDim)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-wake-failed-note")
                if let onWake {
                    Button("Retry", action: onWake)
                        .buttonStyle(.capsule(.secondary, .compact))
                        .accessibilityIdentifier("chat-wake-retry-button")
                }
            case .waking, .awake:
                EmptyView()
            }
        }
        .padding(DesignTokens.Space.screenInset)
        .frame(maxWidth: 320)
        .background(shape.fill(Palette.surface))
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .padding(.horizontal, DesignTokens.Space.screenInset)
    }

    @ViewBuilder private var recapDivider: some View {
        if let recap = model.recap, model.working == nil, model.compacting == nil,
           agentStatus != "working", !model.hasPendingSend {
            VStack(alignment: .leading, spacing: 8) {
                Rectangle().fill(Palette.hairline).frame(height: 1).accessibilityHidden(true)
                ChatInline.text(recap.text, size: 13 * textScale)
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-recap")
        }
    }

    /// A manual refresh that failed: the error with Dismiss. While one runs, only the header's
    /// refresh arrow turns, and one that worked says nothing.
    private var refreshFailureNotice: some View {
        ZStack {
            if let failure = model.refreshFailure {
                Notice(failure,
                       mark: .status(.died),
                       textIdentifier: "chat-refresh-result",
                       action: Notice.Action(title: "Dismiss", identifier: "chat-refresh-dismiss") { model.refreshFailure = nil })
                    .transition(AppMotion.noticeTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: model.refreshFailure != nil)
    }

    /// Something above the text being read moved it by `shift`: the chat's offset follows.
    private func readTextMoved(by shift: Double) {
        guard !followingLatest, !userScrolling else { return }
        scrollPosition.adjustOffset(by: CGFloat(shift))
    }

    /// A row's inputs. Each is narrowed to the row (its own expanded keys, its own hits, the
    /// answer state of its own question), so a change elsewhere leaves it equal and undrawn.
    private func chatRow(_ row: ChatRow, hits: [TranscriptSearchHit], actions: ChatRowActions) -> ChatRowView {
        var keys = Set<String>()
        var rowShowDetails = false
        var rowWorking: TranscriptWorking?
        if case .item(.work(let work)) = row {
            rowShowDetails = showDetails
            // The snapshot describes a running step that is drawn: then no other row takes its sentence.
            if live && work.live && !showDetails, !model.rows.contains(where: \.hasRunningStep) {
                rowWorking = model.working
            }
            if !expanded.isEmpty {
                for key in ["w:" + work.id, "t:" + work.id, "s:" + work.id] where expanded.contains(key) {
                    keys.insert(key)
                }
                let summaryOpen = keys.contains("s:" + work.id) || keys.contains("w:" + work.id)
                for step in work.steps where expanded.contains("d:" + step.id) {
                    if summaryOpen || ChatRowView.showsCollapsedRunningStep(step, in: work, paneLive: live) {
                        keys.insert("d:" + step.id)
                    }
                }
            }
        }
        var recorded = false
        if case .prompt(let prompt) = row { recorded = model.store.outbox.recordedPromptIDs.contains(prompt.id) }
        let askID = row.askID
        var formDraft: AskFormDraft?
        if case .item(.ask(let id, let ask, let pending?)) = row, let form = pending.form ?? ask.form,
           !form.fields.isEmpty {
            formDraft = model.formDraft(askID: id, form: form)
        }
        var suggestionBusy = false
        var suggestionProblem: String?
        if case .item(.topicSuggestion(let id, _)) = row {
            suggestionBusy = model.suggestionBusyID == id
            suggestionProblem = model.suggestionProblem?.suggestionID == id ? model.suggestionProblem?.message : nil
        }
        var replyImageContext: ChatReplyImageContext?
        var replyIsGrowing = false
        var showsListenButton = false
        if case .item(.reply(let replyID, let text, _)) = row {
            showsListenButton = model.finalReplyIDs.contains(replyID)
            if ChatReplyImage.mayContainImage(text) {
                replyIsGrowing = live && (agentStatus == "working" || model.working != nil)
                    && model.rows.last?.id == row.id
                replyImageContext = ChatReplyImageContext(
                    client: client,
                    target: model.target,
                    topic: model.topic,
                    subagent: model.subagent,
                    review: model.review,
                    replyID: replyID,
                    supported: model.imagesSupported
                )
            }
        }
        var rowGitmootMessages: [String: GitmootMessage] = [:]
        var rowGitmootLoading: Set<String> = []
        var rowGitmootErrors: [String: String] = [:]
        let rowAgentMessageIDs: [String] = {
            switch row {
            case .agentMessages(let group):
                return group.exchanges.flatMap { $0.messages.map(\.id) + $0.answers.map(\.id) }
            case .agentSent(let group):
                return group.items.map(\.id)
            case .agentQuiet(let group):
                return group.items.map(\.message.id)
            case .agentGroup(let group):
                return group.rows.flatMap { part -> [String] in
                    switch part {
                    case .messages(let m): return m.exchanges.flatMap { $0.messages.map(\.id) + $0.answers.map(\.id) }
                    case .sent(let s): return s.items.map(\.id)
                    case .quiet(let q): return q.items.map(\.message.id)
                    }
                }
            default:
                return []
            }
        }()
        if case .agentQuiet(let group) = row {
            for item in group.items where expanded.contains(item.openKey) {
                keys.insert(item.openKey)
            }
        } else if case .agentGroup(let group) = row {
            for key in group.openKeys where expanded.contains(key) {
                keys.insert(key)
            }
        } else if case .item(.job(let job)) = row {
            keys.formUnion(job.openFoldKeys(in: expanded))
        } else if case .item(.team(let team)) = row {
            keys.formUnion(team.openKeys(in: expanded))
        } else if case .prompt(let prompt) = row {
            let guestKey = "guest:\(prompt.id)"
            if expanded.contains(guestKey) { keys.insert(guestKey) }
        }
        let guestAppName: String? = {
            guard viewer == .owner,
                  case .prompt(let prompt) = row,
                  case .guest(let rawName, .mcp)? = prompt.author else { return nil }
            let trimmed = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return nil }
            return McpConnectRouter.shared.guestAppNames.clientNamesByLabel[trimmed]
        }()
        let helperStates: [String: TranscriptSubagentStatus] = {
            guard case .item(.team(let team)) = row else { return [:] }
            return team.states(model.subagents)
        }()
        for id in rowAgentMessageIDs where !id.isEmpty {
            let msgKey = "msg:\(id)"
            if expanded.contains(msgKey) { keys.insert(msgKey) }
            if let loaded = model.gitmootMessage(for: id) { rowGitmootMessages[id] = loaded }
            if model.loadingGitmootMessageIDs.contains(id) { rowGitmootLoading.insert(id) }
            if let err = model.gitmootMessageErrors[id] { rowGitmootErrors[id] = err }
        }
        if case .agentMessages(let group) = row {
            for exchange in group.exchanges {
                for msg in exchange.messages where msg.id.isEmpty {
                    let msgKey = "msg:\(msg.text ?? "")"
                    if expanded.contains(msgKey) { keys.insert(msgKey) }
                }
            }
        } else if case .agentGroup(let group) = row {
            for part in group.rows {
                if case .messages(let m) = part {
                    for exchange in m.exchanges {
                        for msg in exchange.messages where msg.id.isEmpty {
                            let msgKey = "msg:\(msg.text ?? "")"
                            if expanded.contains(msgKey) { keys.insert(msgKey) }
                        }
                    }
                }
            }
        }
        let activeInlineFileID: String? = {
            guard case .item(.reply(let replyID, _, _)) = row else { return nil }
            return inlinePage.activeFileID(in: replyID)
        }()
        return ChatRowView(
            row: row, viewer: viewer, client: client, live: live, showDetails: rowShowDetails,
            working: rowWorking,
            agentName: resolvedAgentName,
            canLoadGitmootMessages: !viewer.isGuest && model.gitmootMessageShowSupported == true,
            gitmootMessages: rowGitmootMessages,
            gitmootLoading: rowGitmootLoading,
            gitmootErrors: rowGitmootErrors,
            expanded: keys, guestAppName: guestAppName, helperStates: helperStates, ownHelpers: model.subagent == nil, recorded: recorded,
            answering: askID != nil && model.answeringAskID == askID,
            problem: askID != nil && model.answerProblem?.askID == askID ? model.answerProblem : nil,
            answersRefused: model.answersRefused,
            suggestionBusy: suggestionBusy, suggestionProblem: suggestionProblem,
            formsSupported: model.formsSupported, formDraft: formDraft,
            replyImageContext: replyImageContext,
            replyIsGrowing: replyIsGrowing,
            showsListenButton: showsListenButton,
            activeInlineFileID: activeInlineFileID,
            inlineChatHeight: activeInlineFileID != nil ? chatHeight : 0,
            hits: hits, query: hits.isEmpty ? "" : searchKey.query,
            selectedHitID: hits.isEmpty ? nil : selectedSearchHit,
            highlighted: highlightedRowID == row.id,
            arrivalOrder: model.arrivalOrder(for: row.id),
            arrivedPartOrders: model.arrivedPartOrders(for: row.id),
            actions: actions)
    }

    private func pruneInlinePageIfMissing() {
        guard inlinePage.active != nil else { return }
        let start = drawnStart
        guard start < model.rows.count else {
            inlinePage.hide()
            return
        }
        let visibleReplyIDs = Set(model.rows[start...].compactMap(\.replyEntryID))
        inlinePage.hideIfMissing(validReplyIDs: visibleReplyIDs)
    }

    private var rowActions: ChatRowActions {
        ChatRowActions(
            toggle: { key in
                withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { toggle(key) }
            },
            toggleAgentMessage: { key, opening, loadID in
                if let loadID {
                    holdChatForBubbleResize(opening: true, settle: false)
                    expanded.insert(key)
                    let anim = ChatBubbleMotion.height(opening: true, reduceMotion: reduceMotion)
                    Task {
                        let loaded = await model.loadGitmootMessage(
                            id: loadID,
                            client: client,
                            isGuest: viewer.isGuest,
                            automatic: false,
                            animation: anim
                        )
                        if loaded {
                            holdChatForBubbleResize(opening: true, settle: true)
                        } else {
                            expanded.remove(key)
                            settleChatAfterBubbleResize(opening: true)
                        }
                    }
                } else {
                    holdChatForBubbleResize(opening: opening, settle: true)
                    withAnimation(ChatBubbleMotion.height(opening: opening, reduceMotion: reduceMotion)) {
                        if opening { expanded.insert(key) } else { expanded.remove(key) }
                    }
                }
            },
            toggleQuiet: { group in
                let opening = !group.isOpen(in: expanded)
                holdChatForBubbleResize(opening: opening, settle: true)
                withAnimation(ChatBubbleMotion.height(opening: opening, reduceMotion: reduceMotion)) {
                    group.toggleOpen(in: &expanded)
                }
            },
            toggleAgentGroup: { group in
                let opening = !group.isOpen(in: expanded)
                holdChatForBubbleResize(opening: opening, settle: true)
                withAnimation(ChatBubbleMotion.height(opening: opening, reduceMotion: reduceMotion)) {
                    group.toggleOpen(in: &expanded)
                }
            },
            toggleJobFold: { job in
                let opening = !job.isFoldOpen(in: expanded)
                holdChatForBubbleResize(opening: opening, settle: true)
                withAnimation(ChatBubbleMotion.height(opening: opening, reduceMotion: reduceMotion)) {
                    job.toggleFold(in: &expanded)
                }
            },
            toggleHelper: { helper in
                let opening = !helper.isOpen(in: expanded)
                holdChatForBubbleResize(opening: opening, settle: true)
                withAnimation(ChatBubbleMotion.height(opening: opening, reduceMotion: reduceMotion)) {
                    helper.setOpen(opening, in: &expanded)
                }
            },
            readingTop: topInset,
            readTextMoved: readTextMoved,
            openNote: { note, tsMs in model.presentation.sheet = .note(note, tsMs: tsMs) },
            openJobNote: { note, tsMs, title in model.presentation.sheet = .note(note, tsMs: tsMs, jobTitle: title) },
            loadGitmootMessage: { id, automatic in
                Task { await model.loadGitmootMessage(id: id, client: client, isGuest: viewer.isGuest, automatic: automatic) }
            },
            openQuestion: { id in model.presentation.sheet = .question(id: id) },
            answer: { id, option in Task { await model.answer(client: client, askID: id, option: option) } },
            dismissAsk: { id in Task { await model.dismissAsk(client: client, askID: id) } },
            submitForm: { id, draft in
                // The answer moves the conversation on: the chat follows it again. Like Jump to
                // latest, that retires an up-arrow jump, whose settle would otherwise read the
                // move as one that stopped short and scroll back to its prompt, and the review's
                // reveal, which would hold the card's top on screen against the follow.
                formReveal.pending = false
                if findRequest == nil {
                    cancelPromptNavigation()
                    followingLatest = true
                } else {
                    followingLatest = false
                }
                Task { await model.answerForm(client: client, askID: id, draft: draft) }
            },
            formReviewOpened: { frame in
                formReveal.pending = true
                revealFormTop(frame)
            },
            formReviewLaidOut: { frame in revealFormTop(frame) },
            canAnswer: model.answersQuestions,
            openTerminal: {
                model.presentation.sheet = nil
                onOpenTerminal()
            },
            selectText: { text in model.presentation.sheet = .selectText(text) },
            startSuggestion: { id in
                Task {
                    guard let topicID = await model.acceptSuggestion(client: client, suggestionID: id) else { return }
                    onOpenTopic?(topicID)
                }
            },
            dismissSuggestion: { id in Task { await model.dismissSuggestion(client: client, suggestionID: id) } },
            clearSuggestionProblem: { model.clearSuggestionProblem() },
            openTopic: onOpenTopic,
            listen: { replyID, text in
                ReplyListener.shared.listen(id: replyID, text: text)
            },
            toggleInlinePage: { replyID, fileID in
                let key = InlinePageKey(replyID: replyID, fileID: fileID)
                let opening = !inlinePage.isShowing(key)
                holdChatForBubbleResize(opening: opening, settle: true)
                inlinePage.toggle(key)
            },
            inlinePageHeightChanged: {
                holdChatForBubbleResize(opening: true, settle: true)
            })
    }

    /// A form's review is open and asked to be shown from its top (`ChatFormReveal`). A card
    /// taller than the chat, followed to its tail, would hide its top ("Check your answers"
    /// and the first answers) under the header: the chat shows the card from its top instead,
    /// and stops following until Submit. Called with each layout of the card, so the reveal
    /// lands once the step's change and the follow to the tail have; reader input ends it.
    /// The move is the app's, not reader input (`ChatPromptTops.readerInput`), but it retires
    /// an up-arrow jump still settling, so the jump's correction does not scroll back to its
    /// prompt; the up arrow then searches from the form.
    private func revealFormTop(_ frame: CGRect) {
        guard formReveal.pending, findRequest == nil else { return }
        // A drag that has begun but not been sampled yet already has the chat.
        if let view = scrollPosition.view, view.isDragging || view.isDecelerating {
            formReveal.pending = false
            return
        }
        guard scrollPosition.revealTop(frame, margin: 16, atTail: followingLatest) else { return }
        cancelPromptNavigation()
        followingLatest = false
    }

    // MARK: - My previous message (the up arrow)

    /// The up arrow is for the owner's own conversation with the agent: not a guest (whose
    /// prompts are not the owner's) and not a subagent's or a review's read-only transcript.
    private var offersPreviousMine: Bool {
        viewer == .owner && !model.store.pagesSideConversation
    }

    /// Retires any active prompt jump, `Up` older-page search, and paging anchor.
    private func cancelPromptNavigation(clearPending: Bool = true) {
        promptTops.cancelNavigation()
        if findingPreviousMine { findingPreviousMine = false }
        if clearPending { model.clearPendingPromptJump() }
    }

    /// Reader drag/deceleration/wheel input, on every sample: retires everything a jump, search
    /// or older-page fetch was going to do to the scroll position, through the one fail-safe
    /// path (`ChatPromptTops.readerInput`, #1242). Never pages by itself: a top-sentinel check a
    /// cancelled jump deferred runs once the takeover settles (`handleReaderTakeoverSettled`).
    private func handleReaderScrollInput() {
        scrollPosition.stopGlide()
        foldScrollHold.readerScrolled()
        bubbleResizeSettleTask?.cancel()
        bubbleResizeSettleTask = nil
        bubbleResizeGeneration &+= 1
        formReveal.pending = false
        model.clearPendingPromptJump()
        retirePromptNavigationForReaderInput()
    }

    private func retirePromptNavigationForReaderInput() {
        promptTops.readerInput()
        if findingPreviousMine { findingPreviousMine = false }
    }

    /// The reader's drag and deceleration, or wheel gesture, ended: recheck the top sentinel
    /// once, from its geometry now, if a jump the reader took over had deferred it.
    private func handleReaderTakeoverSettled(_ proxy: ScrollViewProxy) {
        if promptTops.readerTakeoverSettled(
            topVisible: topVisible,
            finding: promptTops.finding || findRequest != nil,
            hasPendingJump: model.pendingPromptJumpTurnID != nil
        ) {
            showOlder(proxy)
        }
    }

    /// Unified prompt navigation targets shared by activation (`jumpToPreviousMine`,
    /// `jumpToNextMine`) and `ChatPromptNavigationOverlay`.
    private var promptNavigationTargets: TranscriptPreviousMine.NavigationTargets {
        TranscriptPreviousMine.targets(
            in: model.turns,
            boundary: promptTops.boundary,
            lastJump: promptTops.lastJump,
            offset: scrollPosition.offset.map(Double.init),
            hasOlder: model.hasOlder,
            honoursOrigin: honoursTurnOrigin
        )
    }

    /// The drawn prompt rows changed (a rebuild, a new page, a reload that dropped or reordered
    /// prompts, or the render window moved): hand their IDs, in order, to the boundary tracker
    /// so the boundary never names a prompt that is no longer drawn (#1242).
    private func refreshDrawnPrompts() {
        let rows = model.rows
        let ids = drawnStart < rows.count ? rows[drawnStart...].compactMap(\.promptTurnID) : []
        promptTops.setDrawnPrompts(ids)
    }

    private func promptTopChanged(_ turnID: String, edge: TranscriptPreviousMine.PromptEdge) {
        promptTops.reportEdge(turnID, edge)
    }

    /// A row's exposure changed: a new revision or cover is stamped now (its dwell starts
    /// over); the same one again keeps its stamp.
    private func replySeenChanged(_ replyID: String, exposure: ChatRowExposure?) {
        if let exposure {
            if replyRows.onScreen[replyID]?.isCurrent(revision: exposure.revision, cover: exposure.cover) == true {
                return
            }
            replyRows.onScreen[replyID] = PromptLogRowSample(revision: exposure.revision, cover: exposure.cover,
                                                             taken: SeenClock.now)
        } else {
            replyRows.onScreen[replyID] = nil
        }
        publishSeenReplies()
    }

    /// A reply on screen counts as seen only once the chat has landed (its first scroll to
    /// the newest turn done: before that, rows pass through the viewport on the way down) and
    /// while the chat is the front view. Whether each sample is still current (the turns and
    /// the composer cover it was taken under) is the reader's to judge, against the model's
    /// turns and cover then (`PromptLogSeenChat`).
    private func publishSeenReplies() {
        model.setSeenReplies(landed && isActive ? replyRows.onScreen : [:])
    }

    /// Scrolls to the owner's previous message above the current prompt anchor / viewport,
    /// loading older pages until one turns up or the history ends. Uses the shared monotonic
    /// navigation generation so a later history pick, `Down`, `Jump to latest`, Find, drag,
    /// or pane switch supersedes any in-flight older-page fetch (the page still merges into
    /// `turns`, but the stale search never scrolls over the newer navigation).
    private func jumpToPreviousMine(_ proxy: ScrollViewProxy) {
        guard !promptTops.jumpCoordinator.isSearchingPrevious else { return }
        let nav = promptNavigationTargets
        switch nav.previous {
        case .jump(let turnID):
            startPromptJump(turnID, proxy)
            return
        case .none:
            return
        case .loadOlder:
            break
        }
        scrollPosition.stopDeceleration()
        let searchGen = promptTops.jumpCoordinator.beginPreviousSearch()
        findingPreviousMine = true
        let anchor = nav.anchor
        Task { @MainActor in
            defer {
                promptTops.jumpCoordinator.endPreviousSearch(generation: searchGen)
                findingPreviousMine = promptTops.jumpCoordinator.isSearchingPrevious
            }
            while promptTops.jumpCoordinator.isCurrentSearch(generation: searchGen), !Task.isCancelled {
                switch TranscriptPreviousMine.previousStep(in: model.turns, from: anchor, hasOlder: model.hasOlder,
                                                           honoursOrigin: honoursTurnOrigin) {
                case .jump(let turnID):
                    startPromptJump(turnID, proxy)
                    return
                case .none:
                    return
                case .loadOlder:
                    if model.loadingOlder {
                        // The top of the list (or an earlier superseded search) is already fetching.
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        continue
                    }
                    await model.loadOlder(client: client)
                    if model.olderFailed { return }
                }
            }
        }
    }

    /// Steps directly to the next newer owner prompt below the current position.
    private func jumpToNextMine(_ proxy: ScrollViewProxy) {
        guard let targetID = promptNavigationTargets.nextTurnID else { return }
        startPromptJump(targetID, proxy)
    }

    /// Row index of the prompt currently nearest the viewport top, used by `ChatPromptJumpPlan`
    /// to decide whether a jump is a short in-window hop or a far instant jump.
    private var currentAnchorRowIndex: Int? {
        if let jumpID = promptTops.lastJump?.turnID, let index = model.rowIndex["prompt:" + jumpID] {
            return index
        }
        if let boundary = promptTops.boundary?.turnID, let index = model.rowIndex["prompt:" + boundary] {
            return index
        }
        return model.rows.isEmpty ? nil : model.rows.count - 1
    }

    private struct PreparedPromptJump {
        let turnID: String
        let plan: ChatPromptJumpPlan
        let generation: Int
    }

    /// Starts a prompt jump synchronously (advancing the shared monotonic navigation generation,
    /// superseding any in-flight `Up` older-page search, updating `lastJump`, and widening the
    /// render window immediately) and then performs the scroll and settle asynchronously.
    private func startPromptJump(_ turnID: String, _ proxy: ScrollViewProxy) {
        guard let prepared = preparePromptJump(turnID) else { return }
        Task { @MainActor in
            await finishPromptJump(prepared, proxy)
        }
    }

    /// Synchronous setup for a prompt jump: widens `drawWindow` in one non-animated step when
    /// the prompt lies above `drawnStart`, advances the shared navigation generation, records
    /// `lastJump`, and suppresses competing tail-follow and top-sentinel paging immediately.
    private func preparePromptJump(_ turnID: String) -> PreparedPromptJump? {
        let rowID = "prompt:" + turnID
        guard let index = model.rowIndex[rowID],
              let plan = ChatPromptJumpPlan.plan(
                  targetRowIndex: index,
                  targetRowID: rowID,
                  currentDrawnStart: drawnStart,
                  currentAnchorIndex: currentAnchorRowIndex,
                  totalRows: model.rows.count,
                  reduceMotion: reduceMotion || !AppMotion.allowed
              ) else { return nil }
        let generation = promptTops.jumpCoordinator.beginJump(to: turnID)
        if topVisible {
            promptTops.jumpCoordinator.noteTopSentinelSuppressed()
        }
        promptTops.scrollIssuedGeneration = nil
        if findingPreviousMine { findingPreviousMine = false }
        promptTops.lastJump = TranscriptPreviousMine.LastJump(turnID: turnID)
        // From here on, reader input takes the jump over (`ChatPromptTops.readerInput`).
        promptTops.settle = TranscriptPreviousMine.Settle()
        formReveal.pending = false
        scrollPosition.stopDeceleration()
        userScrolling = false
        followingLatest = false
        atBottom = false
        if plan.needsWindowWidening {
            // Undrawn, the row reports nothing: what it reported before it left the window is stale.
            promptTops.reportEdge(turnID, nil)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                drawWindow = windowStarting(at: plan.windowStartIndex)
            }
        }
        return PreparedPromptJump(turnID: turnID, plan: plan, generation: generation)
    }

    /// Completes a prepared jump: waits briefly if the window just widened or the scroll view
    /// is still attaching (e.g. cold Terminal → Chat switch), scrolls directly to the prompt,
    /// pulses the arrival highlight, and settles the jump.
    private func finishPromptJump(_ prepared: PreparedPromptJump, _ proxy: ScrollViewProxy) async {
        let turnID = prepared.turnID
        let plan = prepared.plan
        let generation = prepared.generation
        if plan.needsWindowWidening || scrollPosition.view == nil {
            // Wait briefly for newly inserted rows and/or initial scroll view attachment (at most
            // ~160 ms), breaking immediately once ready.
            for attempt in 0..<20 {
                try? await Task.sleep(nanoseconds: 8_000_000)
                guard isCurrentJump(turnID, generation) else { return }
                let scrollReady = scrollPosition.view != nil
                if plan.needsWindowWidening {
                    let probeReady = offersPreviousMine ? promptTops.hasEdge(turnID) : (attempt >= 1)
                    if scrollReady && probeReady { break }
                } else if scrollReady {
                    break
                }
            }
        }
        // The reader or another navigation may have superseded this jump while waiting.
        guard isCurrentJump(turnID, generation) else { return }
        if plan.shouldAnimate {
            withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(plan.targetRowID, anchor: .top) }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(plan.targetRowID, anchor: .top)
            }
        }
        promptTops.scrollIssuedGeneration = generation
        pulseArrival(rowID: plan.targetRowID)
        await settleJump(turnID, generation: generation, initialDelayMs: plan.settleInitialDelayMs, proxy)
    }

    /// Briefly pulses a brand hairline ring around a jumped-to row (search or prompt navigation)
    /// so the reader's eye lands directly on the target.
    private func pulseArrival(rowID: String) {
        guard AppMotion.allowed else { return }
        highlightClearTask?.cancel()
        withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
            highlightedRowID = rowID
        }
        highlightClearTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(950))
            guard !Task.isCancelled else { return }
            withAnimation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.35)) {
                if highlightedRowID == rowID { highlightedRowID = nil }
            }
        }
    }

    /// Makes sure the jump arrived, then records the offset it settled at; from then on any
    /// other move of the chat (search, a drag, Jump to latest, an older page's anchor) retires
    /// it. When the jump lands or settles clamped at the bottom (e.g. jumping to the latest
    /// answered prompt), restores `followingLatest = true` so live replies keep following even if
    /// live output arrived during settle. When a top-sentinel event was deferred during this jump
    /// and the sentinel is still visible on settle, dispatches `showOlder` once.
    private func settleJump(_ turnID: String, generation: Int, initialDelayMs: UInt64,
                            _ proxy: ScrollViewProxy) async {
        var settledAtBottom = false
        defer {
            let userInteracting = userScrolling
                || (scrollPosition.view?.isDragging == true)
                || (scrollPosition.view?.isDecelerating == true)
            let completion = promptTops.jumpCoordinator.finishJump(
                generation: generation,
                settledAtBottom: settledAtBottom,
                topSentinelVisible: topVisible,
                finding: promptTops.finding || findRequest != nil,
                userInteracting: userInteracting,
                hasPendingJump: model.pendingPromptJumpTurnID != nil
            )
            if promptTops.scrollIssuedGeneration == generation {
                promptTops.scrollIssuedGeneration = nil
            }
            if completion.restoreTailFollow {
                followingLatest = true
                if scrollPosition.isAtBottom {
                    atBottom = true
                } else {
                    scrollPosition.jumpToLatest()
                    atBottom = scrollPosition.isAtBottom
                }
            }
            if completion.shouldCheckOlder {
                showOlder(proxy)
            }
        }
        try? await Task.sleep(nanoseconds: initialDelayMs * 1_000_000)
        while isCurrentJump(turnID, generation) {
            let promptAbove = promptTops.isAbove(turnID)
            switch promptTops.settle.sample(offset: scrollPosition.offset.map(Double.init),
                                            contentHeight: scrollPosition.contentHeight.map(Double.init),
                                            promptAbove: promptAbove) {
            case .wait:
                if !promptAbove, scrollPosition.isAtBottom {
                    promptTops.jumpCoordinator.noteJumpLandedAtBottom(generation: generation)
                }
                try? await Task.sleep(for: TranscriptPreviousMine.Settle.sampleInterval)
            case .correct:
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo("prompt:" + turnID, anchor: .top)
                }
                try? await Task.sleep(for: TranscriptPreviousMine.Settle.sampleInterval)
            case .settled(let offset):
                promptTops.lastJump?.offset = offset
                if !promptAbove, scrollPosition.isAtBottom {
                    promptTops.jumpCoordinator.noteJumpLandedAtBottom(generation: generation)
                }
                settledAtBottom = scrollPosition.isAtBottom
                return
            case .retire:
                // Something else moved the chat: the same fail-safe retirement as reader input,
                // so defer never revives the jump or restores tail-follow. A top-sentinel check it
                // deferred runs when the takeover settles: now, unless a drag or deceleration the
                // observer saw is still under way (its end settles it).
                retirePromptNavigationForReaderInput()
                if !userScrolling {
                    handleReaderTakeoverSettled(proxy)
                }
                return
            case .giveUp:
                if !promptAbove, scrollPosition.isAtBottom {
                    promptTops.jumpCoordinator.noteJumpLandedAtBottom(generation: generation)
                }
                settledAtBottom = scrollPosition.isAtBottom
                return
            }
        }
    }

    /// The jump to `turnID` is the latest one, and nothing (search, a drag, Jump to latest)
    /// has retired it since.
    private func isCurrentJump(_ turnID: String, _ generation: Int) -> Bool {
        promptTops.jumpCoordinator.isCurrent(turnID: turnID, generation: generation)
            && promptTops.lastJump?.turnID == turnID
    }

    // MARK: - Top of the list

    @ViewBuilder
    private func topSentinel(_ proxy: ScrollViewProxy) -> some View {
        Group {
            if model.loadingOlder {
                HStack(spacing: 8) {
                    Spinner().foregroundStyle(Palette.textDim)
                    Text("Loading earlier messages").font(Typography.app(13 * textScale)).foregroundStyle(Palette.textDim)
                }
                .accessibilityIdentifier("chat-older-loading")
            } else if model.olderFailed {
                Button { loadOlder(proxy, retry: true) } label: {
                    Text("Couldn't load earlier messages · Retry").font(Typography.app(13 * textScale, .medium))
                        .foregroundStyle(Palette.textDim)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat-older-retry")
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 1)
        .onGeometryChange(for: Bool.self) { proxyGeometry in
            proxyGeometry.frame(in: .named(Self.scrollSpace)).maxY > -40
        } action: { visible in
            topVisible = visible
            if visible { showOlder(proxy) }
        }
        // `landed` flips after the first scroll; the sentinel may already be on screen.
        .onChange(of: landed) { _, _ in if topVisible { showOlder(proxy) } }
    }

    // MARK: - The drawn window

    /// The first drawn row's index in `model.rows`: the window's top row, with the day label
    /// over it.
    private var drawnStart: Int {
        let rows = model.rows
        if case .from(let id) = drawWindow, let index = model.rowIndex[id] {
            if index > 0, case .day = rows[index - 1] { return index - 1 }
            return index
        }
        return max(0, rows.count - Self.renderWindow)
    }

    /// The window whose top is row `index` (clamped to the rows). Its top is never a day
    /// label, which comes and goes as older turns merge above it: the prompt under the label
    /// is the top, and draws its label with it. Older rows merged above a window stay
    /// undrawn until a reveal, so a fetch never lays out a whole page at once.
    private func windowStarting(at index: Int) -> ChatWindow {
        let rows = model.rows
        guard !rows.isEmpty else { return .newest }
        var index = min(max(index, 0), rows.count - 1)
        if case .day = rows[index], index + 1 < rows.count { index += 1 }
        return .from(rows[index].id)
    }

    /// The row a reveal or a fetch keeps in place: the top drawn row, or the prompt under it
    /// when that is a day label (which may go when older turns merge above it).
    private var anchorRowID: String? {
        let rows = model.rows
        var index = drawnStart
        guard index < rows.count else { return nil }
        if case .day = rows[index], index + 1 < rows.count { index += 1 }
        return rows[index].id
    }

    /// New rows arrived while the chat follows its tail: once the window holds more than
    /// `followedWindowCap` rows, its top slides down to the newest `renderWindow`. The rows that
    /// go are above the screen, so the reader sees nothing move; the tail is put back before the
    /// next frame. A reader who scrolled up stops following, and keeps every row until they
    /// come back down. Not while a send glides in or a search holds the chat.
    private func slideWindowToTail() {
        let count = model.rows.count
        guard promptTops.jumpCoordinator.allowsWindowSlideToTail(
            landed: landed,
            followingLatest: followingLatest,
            finding: findRequest != nil,
            sendIsLanding: model.sendIsLanding,
            hasPendingJump: model.pendingPromptJumpTurnID != nil
        ), count - drawnStart > Self.followedWindowCap else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { drawWindow = windowStarting(at: count - Self.renderWindow) }
        let position = scrollPosition
        Task { @MainActor in position.jumpToLatest() }
    }

    /// Reveals already-loaded rows above `drawnStart` from the CURRENT top row when an
    /// older-page fetch landed after its own anchor was retired (reader input, Find, a jump)
    /// while the top sentinel is still on screen. Never starts a new fetch, and shares the
    /// single restore owner in `showOlder`.
    private func revealStrandedOlder(_ proxy: ScrollViewProxy) {
        guard topVisible else { return }
        showOlder(proxy, fetches: false)
    }

    /// Widens the rendered window to `targetStart` and puts the chat back in its place under a
    /// single restore owner (`OlderRowsRestore`): `anchor` back at the top, or, when the reader
    /// moves the chat meanwhile, down by the height of the new rows. The owner's follow-up
    /// (`.revealOnly` for a loaded-window reveal, `.none` for a newly fetched page) may be upgraded
    /// while it runs, and is dispatched once after the scroll settles.
    private func restoreOlderWindow(_ proxy: ScrollViewProxy, to anchor: String,
                                    targetStart: Int, navigation: Int,
                                    initialFollowUp: OlderRowsRestore.FollowUp) {
        guard let claim = promptTops.olderRestore.claim(for: navigation, navigation: promptTops.navigation,
                                                        followUp: initialFollowUp) else { return }
        let heightBefore = scrollPosition.contentHeight
        drawWindow = windowStarting(at: targetStart)
        Task {
            try? await Task.sleep(nanoseconds: 30_000_000)
            // A busy phone may not have laid the new rows out yet: their height is what a shift needs.
            for _ in 0..<10 where scrollPosition.contentHeight == heightBefore {
                guard promptTops.olderRestore.placement(for: claim, navigation: promptTops.navigation) == .shift
                else { break }
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
            switch promptTops.olderRestore.placement(for: claim, navigation: promptTops.navigation) {
            case nil:
                return
            case .shift:
                if let heightBefore, let height = scrollPosition.contentHeight {
                    scrollPosition.adjustOffset(by: height - heightBefore)
                }
            case .anchor:
                proxy.scrollTo(drawnID(of: anchor), anchor: .top)
            }
            promptTops.jumpCoordinator.anchorRestoreSettled(generation: navigation)
            if promptTops.olderRestore.hasFollowUp {
                // Give layout a beat to re-measure top-sentinel visibility after the scroll before
                // honoring the follow-up once ownership is released.
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            let pending = promptTops.olderRestore.release(claim, navigation: promptTops.navigation)
            guard landed else { return }
            switch pending {
            case .none:
                break
            case .revealOnly:
                if topVisible { showOlder(proxy, fetches: false) }
            case .fetchAllowed:
                if topVisible { showOlder(proxy, fetches: true) }
            case .retryFetch:
                loadOlder(proxy, retry: true)
            }
        }
    }

    /// What a row is drawn as now: itself, or once messages loaded above it joined it, its part
    /// of the open group, or the closed line.
    private func drawnID(of rowID: String) -> String {
        guard let index = model.rowIndex[rowID], model.rows[index].id != rowID else { return rowID }
        let row = model.rows[index]
        if case .agentGroup(let group) = row, group.isOpen(in: expanded),
           let part = group.rows.first(where: { $0.rowIDs.contains { "item:" + $0 == rowID } }) {
            return "part:" + part.id
        }
        return row.id
    }

    /// The reader reached the top: the next window of rows already loaded, else the next
    /// older page. Either way the row that was on top stays where it was. `fetches` false: a
    /// window only, as when a revealed window still does not reach the screen's top.
    private func showOlder(_ proxy: ScrollViewProxy, fetches: Bool = true) {
        guard landed, !promptTops.finding else { return }
        if promptTops.jumpCoordinator.suppressesTopSentinelPaging {
            promptTops.jumpCoordinator.noteTopSentinelSuppressed()
            return
        }
        let start = drawnStart
        guard start > 0 else {
            if fetches { loadOlder(proxy) }
            return
        }
        guard let anchor = anchorRowID else { return }
        restoreOlderWindow(proxy, to: anchor, targetStart: start - Self.renderWindow,
                           navigation: promptTops.navigation, initialFollowUp: .revealOnly)
    }

    /// Fetches the next older page and draws its newest window above the row that was on
    /// top, which stays where it was.
    private func loadOlder(_ proxy: ScrollViewProxy, retry: Bool = false) {
        guard landed, !promptTops.finding,
              model.hasOlder, !model.loadingOlder, retry || !model.olderFailed else { return }
        if promptTops.olderRestore.isActive(navigation: promptTops.navigation) {
            promptTops.olderRestore.deferFetch(navigation: promptTops.navigation, retry: retry)
            return
        }
        let anchor = anchorRowID
        let ticket = promptTops.jumpCoordinator.beginOlderFetch()
        Task {
            let page = await model.loadOlder(client: client)
            // The page merges whatever happened meanwhile; only the scroll position depends on
            // it. Reader input or any navigation since the fetch started retired its anchor, so
            // it is never scrolled back to (#1242): the page is drawn from the current top only
            // when the top sentinel is on screen now, else it waits for the reader to get there.
            // A page that changed no rows (failed, duplicates, non-rendering entries) draws
            // nothing (#897). One that only made the top row's step group longer leaves the
            // sentinel on screen, where it never fires again, so the next page is asked for here.
            switch promptTops.jumpCoordinator.olderPageLanded(ticket, page: page, topSentinelVisible: topVisible) {
            case .restoreAnchor:
                guard let anchor, let index = model.rowIndex[anchor] else { return }
                restoreOlderWindow(proxy, to: anchor, targetStart: index - Self.renderWindow,
                                   navigation: ticket.generation, initialFollowUp: .none)
            case .revealFromCurrentTop:
                revealStrandedOlder(proxy)
            case .fetchNext:
                showOlder(proxy)
            case .mergeOnly:
                break
            }
        }
    }

    /// The UI tests' `chat-copy-probe` (`ChatCopyProbe`) and `chat-row-renders`
    /// (`ChatRowRenderProbe`), in a mock run only.
    @ViewBuilder private var copyProbe: some View {
        #if DEBUG
        if ScreenshotMock.mode != nil {
            ChatCopyProbe()
            ChatRowRenderProbe()
        }
        #endif
    }

    /// A board card's heading: what it is, then what it says in short.
    private func boardHeading(_ name: String, _ summary: String, open: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            ChatFoldChevron(open: open).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(name).font(Typography.app(14 * textScale, .semibold)).foregroundStyle(Palette.text)
            Text(summary).font(Typography.app(14 * textScale)).foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func toggle(_ key: String) {
        if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
    }

    private func syncOpenGroups() {
        // A chat that is just being loaded again has no rows yet: nothing in it closed.
        guard !expanded.isEmpty, !model.rows.isEmpty else { return }
        var next = expanded
        var jobs: [JobTimelineRow] = []
        for row in model.rows {
            if case .agentGroup(let group) = row {
                group.syncOpenKeys(in: &next)
            } else if case .item(.job(let job)) = row {
                jobs.append(job)
            }
        }
        JobTimelineRow.syncFoldKeys(of: jobs, in: &next)
        if next != expanded { expanded = next }
    }

    /// Holds the chat still while an agent message bubble or fold opens or closes so its top edge
    /// stays where the reader is (with motion and with Reduce Motion). Once the resize settles,
    /// closing at the chat's end resumes following its end, whatever came in meanwhile.
    private func holdChatForBubbleResize(opening: Bool, settle: Bool) {
        scrollPosition.stopGlide()
        foldScrollHold.begin(followingEnd: followingLatest)
        if followingLatest { followingLatest = false }
        bubbleResizeSettleTask?.cancel()
        bubbleResizeSettleTask = nil
        bubbleResizeGeneration &+= 1
        guard settle else { return }
        let generation = bubbleResizeGeneration
        let animated = ChatBubbleMotion.allowed && !reduceMotion
        let delaySeconds = animated
            ? (opening ? ChatBubbleMotion.unfoldDuration : ChatBubbleMotion.foldDuration) + 0.03
            : 0.03
        bubbleResizeSettleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled, bubbleResizeGeneration == generation else { return }
            bubbleResizeSettleTask = nil
            settleChatAfterBubbleResize(opening: opening)
        }
    }

    private func settleChatAfterBubbleResize(opening: Bool) {
        guard !userScrolling else { return }
        let canFollow = promptTops.jumpCoordinator.allowsDecelerationTailReengage(
            isAtBottom: true,
            finding: findRequest != nil,
            hasPendingJump: model.pendingPromptJumpTurnID != nil
        )
        let distance = Double(scrollPosition.distanceFromBottom ?? .greatestFiniteMagnitude)
        let shouldFollow = canFollow && foldScrollHold.finish(
            opening: opening,
            isAtBottom: scrollPosition.isAtBottom,
            distanceFromBottom: distance,
            slack: Double(48 * textScale)
        )
        followingLatest = shouldFollow
        if shouldFollow {
            scrollPosition.jumpToLatest()
        }
        let bottom = scrollPosition.isAtBottom
        if atBottom != bottom { atBottom = bottom }
    }

    /// omp's `task` subagents, like the terminal's Subagents box: each running one with what
    /// it does now and for how long, the finished ones folded into one line. An owner's row
    /// with a transcript opens that conversation read-only; a guest's rows do not open.
    private func subagentsCard(_ subagents: [TranscriptSubagent]) -> some View {
        let running = subagents.filter(\.status.isRunning)
        let finished = subagents.filter { !$0.status.isRunning }
        let open = !expanded.contains("subagents-closed")
        let showsFinished = expanded.contains("subagents-finished")
        let summary = running.isEmpty ? "\(finished.count) finished" : "\(running.count) running"
        return VStack(alignment: .leading, spacing: 8) {
            Button { toggleCard("subagents-closed") } label: {
                boardHeading("Helpers", summary, open: open)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Helpers, \(summary)")
            .accessibilityHint(open ? "Hides the helpers" : "Shows the helpers")
            .accessibilityIdentifier("chat-subagents-toggle")
            if open {
                ForEach(running) { subagentRow($0) }
                if !finished.isEmpty {
                    Button { toggleCard("subagents-finished") } label: {
                        HStack(spacing: 6) {
                            ChatFoldChevron(open: showsFinished, color: Palette.textFaint)
                            Text("\(finished.count) finished")
                                .font(Typography.app(12 * textScale, .semibold)).foregroundStyle(Palette.textFaint)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(finished.count) finished")
                    .accessibilityHint(showsFinished ? "Hides the finished helpers" : "Shows the finished helpers")
                    .accessibilityIdentifier("chat-subagents-finished")
                    if showsFinished {
                        ForEach(finished) { subagentRow($0) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-subagents")
    }

    private func subagentRow(_ subagent: TranscriptSubagent) -> some View {
        ChatSubagentRow(subagent: subagent,
                        opens: (!viewer.isGuest || guestTools) && subagent.hasTranscript && model.store.topic == nil) {
            model.presentation.sheet = .subagent(subagent)
        }
        .equatable()
    }

    /// The gitmoot reviews the agent requested (`gitmoot review request`), like the Subagents
    /// card: each pending one with where it runs and for how long, the finished ones folded
    /// into one line. An owner's row with a transcript opens that review's conversation
    /// read-only; a guest's rows do not open.
    private func reviewsCard(_ reviews: [TranscriptReview]) -> some View {
        let pending = reviews.filter { !$0.isFinished }
        let finished = reviews.filter(\.isFinished)
        let open = !expanded.contains("reviews-closed")
        let showsFinished = expanded.contains("reviews-finished")
        let tally = TranscriptReviewCounts(reviews)
        let counts: [String] = pending.isEmpty
            ? ["\(tally.finished) finished"]
            : [tally.running > 0 ? "\(tally.running) running" : nil,
               tally.queued > 0 ? "\(tally.queued) queued" : nil,
               tally.unconfirmed > 0 ? "\(tally.unconfirmed) pending" : nil].compactMap { $0 }
        return VStack(alignment: .leading, spacing: 8) {
            Button { toggleCard("reviews-closed") } label: {
                boardHeading("Reviews", counts.joined(separator: " · "), open: open)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reviews, \(counts.joined(separator: ", "))")
            .accessibilityHint(open ? "Hides the reviews" : "Shows the reviews")
            .accessibilityIdentifier("chat-gitmoot-reviews-toggle")
            if open {
                ForEach(pending) { reviewRow($0) }
                if !finished.isEmpty {
                    Button { toggleCard("reviews-finished") } label: {
                        HStack(spacing: 6) {
                            ChatFoldChevron(open: showsFinished, color: Palette.textFaint)
                            Text("\(finished.count) finished")
                                .font(Typography.app(12 * textScale, .semibold)).foregroundStyle(Palette.textFaint)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(finished.count) finished")
                    .accessibilityHint(showsFinished ? "Hides the finished reviews" : "Shows the finished reviews")
                    .accessibilityIdentifier("chat-gitmoot-reviews-finished")
                    if showsFinished {
                        ForEach(finished) { reviewRow($0) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-gitmoot-reviews")
    }

    private func reviewRow(_ review: TranscriptReview) -> some View {
        ChatReviewRow(review: review,
                      opens: (!viewer.isGuest || guestTools) && review.hasTranscript && model.store.topic == nil) {
            model.presentation.sheet = .review(review)
        }
        .equatable()
    }

    /// CI / check summaries for PRs and GitHub Actions workflow runs referenced by the agent:
    /// in-progress (including failing checks with pending jobs) and unconfirmed targets first,
    /// confirmed finished targets folded below into a disclosure row. An owner's row opens a
    /// live-updating detail sheet; a guest's rows never open details or external links.
    private func ciChecksCard(_ checks: [TranscriptCiCheck]) -> some View {
        let card = TranscriptCiCardModel(checks, activeColdIDs: model.activeColdCiCheckIDs)
        let open = !expanded.contains("ci-checks-closed")
        let showsFinished = expanded.contains("ci-checks-finished")
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Button { toggleCard("ci-checks-closed") } label: {
                boardHeading("Checks", card.counts.headerSummary, open: open)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(card.accessibilityHeaderLabel)
            .accessibilityHint(open ? "Hides the CI checks" : "Shows the CI checks")
            .accessibilityIdentifier("chat-ci-checks-toggle")
            if open {
                ForEach(card.active) { ciCheckRow($0, isActivelyChecking: card.isActivelyChecking($0)) }
                if !card.finished.isEmpty {
                    Button { toggleCard("ci-checks-finished") } label: {
                        HStack(spacing: DesignTokens.Space.stackSmall) {
                            ChatFoldChevron(open: showsFinished, color: Palette.textFaint)
                            Text(card.counts.finishedDisclosureLabel)
                                .font(Typography.app(DesignTokens.Text.MarkerPill.size * textScale,
                                                     DesignTokens.Text.MarkerPill.weight))
                                .foregroundStyle(Palette.textFaint)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(card.counts.finishedDisclosureLabel.replacingOccurrences(of: " · ", with: ", "))
                    .accessibilityHint(showsFinished ? "Hides the finished CI checks" : "Shows the finished CI checks")
                    .accessibilityIdentifier("chat-ci-checks-finished")
                    if showsFinished {
                        ForEach(card.finished) { ciCheckRow($0, isActivelyChecking: false) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-ci-checks")
    }

    private func ciCheckRow(_ check: TranscriptCiCheck, isActivelyChecking: Bool) -> some View {
        ChatCiCheckRow(check: check,
                       isActivelyChecking: isActivelyChecking,
                       opens: TranscriptCiAccessPolicy.canOpenDetail(isGuest: viewer.isGuest, guestTools: guestTools)) {
            model.presentation.sheet = .ciCheck(id: check.id, initial: check)
        }
        .equatable()
    }

    private func toggleCard(_ key: String) {
        withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) { toggle(key) }
    }

    // MARK: - Status line and board panel (design S1)

    private func setStatusCover(_ height: CGFloat) {
        guard statusCover != height else { return }
        statusCover = height
        model.setStatusCover(Double(height))
    }

    private func statusOverlay(_ status: ChatStatusLine) -> some View {
        VStack(spacing: DesignTokens.Space.stackSmall) {
            if statusBoardOpen {
                statusBoardPanel
                    .transition(ChatBoardMotion.boardTransition(reduceMotion: reduceMotion))
            }
            statusLineBar(status)
        }
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .conversationColumn(cap: ChatStyle.columnWidth)
        .background {
            if statusBoardOpen {
                Button("") {
                    withAnimation(ChatBoardMotion.toggle(opening: false, reduceMotion: reduceMotion)) {
                        statusBoardOpen = false
                    }
                }
                .keyboardShortcut(.escape, modifiers: [])
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
    }

    private var statusBoardMaxHeight: CGFloat {
        let half = chatHeight > 0 ? (chatHeight - composerCover - statusLineHeight - 24) * 0.5 : 320
        return max(180, min(460, half))
    }

    /// The board is the card; what it holds are its sections, parted by a line.
    private func boardSection(first: Bool, fromBottom: Int, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            if !first {
                Rectangle().fill(Palette.hairline).frame(height: DesignTokens.Size.hairline)
            }
            content()
        }
        .modifier(ChatBoardCardEntrance(fromBottom: fromBottom))
    }

    private var statusBoardPanel: some View {
        let hasPlan = !model.currentPlan.isEmpty
        let hasReviews = !model.reviews.isEmpty
        let hasChecks = !model.ciChecks.isEmpty
        let hasAgents = !model.subagents.isEmpty
        let agentsFromBottom = 0
        let checksFromBottom = hasAgents ? 1 : 0
        let reviewsFromBottom = checksFromBottom + (hasChecks ? 1 : 0)
        let planFromBottom = reviewsFromBottom + (hasReviews ? 1 : 0)
        return ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                if hasPlan {
                    boardSection(first: true, fromBottom: planFromBottom) {
                        ChatPlanTopicsView(items: model.currentPlan, expanded: expanded) { key, open in
                            withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                                PlanTopics.setOpen(open, key, in: &expanded)
                            }
                        }
                    }
                }
                if hasReviews {
                    boardSection(first: !hasPlan, fromBottom: reviewsFromBottom) { reviewsCard(model.reviews) }
                }
                if hasChecks {
                    boardSection(first: !hasPlan && !hasReviews, fromBottom: checksFromBottom) { ciChecksCard(model.ciChecks) }
                }
                if hasAgents {
                    boardSection(first: !hasPlan && !hasReviews && !hasChecks, fromBottom: agentsFromBottom) { subagentsCard(model.subagents) }
                }
            }
            .padding(DesignTokens.Space.stackLarge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: statusBoardMaxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .fill(Palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What the agent is doing")
        .accessibilityIdentifier("chat-status-board")
    }

    private func statusDot(for dot: ChatStatusDot) -> StatusDot.Status {
        switch dot {
        case .working: return .working
        case .waiting: return .waiting
        case .done: return .done
        case .idle: return .idle
        }
    }

    private func statusLineBar(_ status: ChatStatusLine) -> some View {
        let spoken = status.count.isEmpty ? status.text : "\(status.text), \(status.count)"
        return Button {
            let opening = !statusBoardOpen
            withAnimation(ChatBoardMotion.toggle(opening: opening, reduceMotion: reduceMotion)) {
                statusBoardOpen = opening
            }
        } label: {
            HStack(spacing: DesignTokens.Space.stackMedium) {
                StatusDot(statusDot(for: status.dot), pulsing: status.dot == .working)
                    .accessibilityHidden(true)
                Text(status.text)
                    .font(Typography.app(14 * textScale, .medium))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !status.count.isEmpty {
                    Text(status.count)
                        .font(Typography.app(13 * textScale))
                        .foregroundStyle(Palette.textDim)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textFaint)
                    .rotationEffect(.degrees(statusBoardOpen ? 180 : 0))
                    .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: statusBoardOpen)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, DesignTokens.Space.stackLarge)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(ground)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(Palette.hairlineQuiet)
                    .frame(height: DesignTokens.Size.hairline)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            let next = max(44, height)
            if statusLineHeight != next { statusLineHeight = next }
        }
        .accessibilityLabel(spoken)
        .accessibilityValue(statusBoardOpen ? "Expanded" : "Collapsed")
        .accessibilityHint(statusBoardOpen ? "Hides to-do, reviews, checks and helpers" : "Shows to-do, reviews, checks and helpers")
        .accessibilityIdentifier("chat-status-line")
    }
}

/// One subagent in the chat's Subagents card. Equatable on what it draws, so a refresh or a
/// toggle that leaves it alone skips it; a running row's elapsed time ticks in its own
/// `TimelineView`, so only that line redraws each second.
private struct ChatSubagentRow: View, Equatable {
    let subagent: TranscriptSubagent
    /// Tapping opens its conversation (an owner's subagent with a transcript).
    let opens: Bool
    let onOpen: () -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: ChatSubagentRow, rhs: ChatSubagentRow) -> Bool {
        lhs.subagent == rhs.subagent && lhs.opens == rhs.opens
    }

    var body: some View {
        if opens {
            Button(action: onOpen) { content }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint("Opens its conversation")
                .accessibilityIdentifier("chat-subagent-row")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel(spoken)
                .accessibilityIdentifier("chat-subagent-row")
        }
    }

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            mark.frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                (Text(subagent.id).fontWeight(.semibold).foregroundColor(Palette.text)
                    + Text(subagent.label.map { ": \($0)" } ?? "").foregroundColor(Palette.textDim))
                    .font(Typography.app(14 * textScale))
                    .lineLimit(1)
                detail
                    .font(Typography.app(12.5 * textScale))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if opens {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Palette.textFaint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var mark: some View {
        switch subagent.status {
        case .running:
            ActivitySpinner(diameter: 10)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
        case .completed:
            Text("✓").font(Typography.app(13 * textScale, .semibold)).foregroundStyle(ChatStyle.ok)
        case .failed, .aborted:
            Text("✗").font(Typography.app(13 * textScale, .semibold)).foregroundStyle(Palette.died)
        case .unknown:
            Text("?").font(Typography.app(13 * textScale, .semibold)).foregroundStyle(Palette.textFaint)
        }
    }

    /// Running: its newest tool intent and how long it has run, ticking. Finished: how it
    /// ended and how long it took.
    @ViewBuilder private var detail: some View {
        if subagent.status.isRunning {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                let elapsed = subagent.startedMs > 0 && nowMs > subagent.startedMs
                    ? TranscriptDuration.format(ms: nowMs - subagent.startedMs) : nil
                HStack(spacing: 0) {
                    if let intent = subagent.lastIntent {
                        Text(elapsed != nil ? "\(intent) · " : intent)
                            .lineLimit(1)
                    }
                    if let elapsed {
                        Text(elapsed)
                            .monospacedDigit()
                            .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: elapsed)
                            .fixedSize()
                    }
                }
            }
        } else {
            Text([statusWord.capitalized, duration].compactMap { $0 }.joined(separator: " · "))
                .monospacedDigit()
        }
    }

    private var statusWord: String {
        switch subagent.status {
        case .running: return "running"
        case .completed: return "completed"
        case .failed: return "failed"
        case .aborted: return "aborted"
        case .unknown: return "status unknown"
        }
    }

    private var duration: String? {
        if let ms = subagent.durationMs { return TranscriptDuration.format(ms: ms) }
        guard let finished = subagent.finishedMs, finished > subagent.startedMs, subagent.startedMs > 0 else { return nil }
        return TranscriptDuration.format(ms: finished - subagent.startedMs)
    }

    private var spoken: String {
        var parts = [subagent.id]
        if let label = subagent.label, !label.isEmpty { parts.append(label) }
        parts.append(statusWord)
        if subagent.status.isRunning {
            if let intent = subagent.lastIntent { parts.append(intent) }
        } else if let duration {
            parts.append(duration)
        }
        return parts.joined(separator: ", ")
    }
}

private extension TranscriptReview {
    /// `PR #697 · herdr`: the pull request and the repo's short name; the repo alone without a
    /// pull request, the run id without either.
    var chatTitle: String {
        let repoName = repo.flatMap { $0.split(separator: "/").last.map(String.init) }
        guard let pullRequest else { return repoName ?? runID }
        return ["PR #\(pullRequest)", repoName].compactMap { $0 }.joined(separator: " · ")
    }

    /// The sandbox template's short name: `gitmoot-omp-review-rust-v1` reads `rust`.
    var sandboxName: String? {
        guard var name = sandbox, !name.isEmpty else { return nil }
        let prefix = "gitmoot-omp-review-"
        if name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
        if let dash = name.lastIndex(of: "-") {
            let version = name[name.index(after: dash)...]
            if version.count > 1, version.first == "v", version.dropFirst().allSatisfy(\.isNumber) {
                name = String(name[..<dash])
            }
        }
        return name.isEmpty ? nil : name
    }
}

/// One gitmoot review in the chat's Gitmoot review card: its pull request, who reviews it and
/// where it runs, and how long it has been pending (ticking in its own `TimelineView`, so only
/// that text redraws each second) or its verdict. Equatable on what it draws, like
/// `ChatSubagentRow`.
private struct ChatReviewRow: View, Equatable {
    let review: TranscriptReview
    /// Tapping opens its conversation (an owner's review with a transcript).
    let opens: Bool
    let onOpen: () -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: ChatReviewRow, rhs: ChatReviewRow) -> Bool {
        lhs.review == rhs.review && lhs.opens == rhs.opens
    }

    var body: some View {
        if opens {
            Button(action: onOpen) { content }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint("Opens its conversation")
                .accessibilityIdentifier("chat-gitmoot-review-row")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityLabel(spoken)
                .accessibilityIdentifier("chat-gitmoot-review-row")
        }
    }

    private var content: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            StatusDot(dot, pulsing: dot == .working)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(review.chatTitle)
                        .font(Typography.app(14 * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    outcome
                        .font(Typography.app(12.5 * textScale))
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                    if opens {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.textFaint)
                    }
                }
                // The place gets the row's full width, under the verdict too: beside a fixed
                // verdict a phone had room for little more than the reviewer, and the host
                // went to "fi…" (herdrup #1119), worse with a longer verdict. A host is one
                // word, so when the line wraps it moves down whole.
                place
                    .font(Typography.app(12.5 * textScale))
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var dot: StatusDot.Status {
        switch review.status {
        case .queued, .cancelled, .unknown: return .idle
        case .running: return .working
        case .approved: return .done
        case .changesRequested: return .waiting
        case .blocked, .failed: return .died
        }
    }

    /// Who reviews it and where: `herdr-astra-review · remote sandbox · rust`, or
    /// `this machine · <host>` (the host in the machine face).
    private var place: Text {
        let reviewer = review.reviewer.map { Text("\($0) · ") } ?? Text("")
        switch review.location {
        case .remote:
            return reviewer + Text("remote sandbox") + (review.sandboxName.map { Text(" · \($0)") } ?? Text(""))
        case .local:
            let host = review.machine.map { Text(" · ") + Text($0).font(Typography.machine(12.5 * textScale)) }
            return reviewer + Text("this machine") + (host ?? Text(""))
        case .unknown:
            return reviewer + Text("location unknown")
        }
    }

    private var placeWords: String {
        let reviewer = review.reviewer.map { "\($0), " } ?? ""
        switch review.location {
        case .remote: return reviewer + (["remote sandbox", review.sandboxName].compactMap { $0 }.joined(separator: ", "))
        case .local: return reviewer + (["this machine", review.machine].compactMap { $0 }.joined(separator: ", "))
        case .unknown: return reviewer + "location unknown"
        }
    }

    /// Pending: how long since it was requested, ticking. Finished: the verdict.
    @ViewBuilder private var outcome: some View {
        if !review.isFinished {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                let elapsed = review.requestedMs > 0 && nowMs > review.requestedMs
                    ? TranscriptDuration.format(ms: nowMs - review.requestedMs) : statusWord
                Text(elapsed)
                    .monospacedDigit()
                    .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: elapsed)
                    .fixedSize()
            }
        } else {
            // The verdict keeps its width; the title beside it truncates first.
            Text(verdict).fixedSize()
        }
    }

    private var statusWord: String {
        switch review.status {
        case .queued: return "queued"
        case .running: return "running"
        case .approved: return "approved"
        case .changesRequested: return "changes requested"
        case .blocked: return "blocked"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        case .unknown: return "status unknown"
        }
    }

    /// `changes requested · 3 findings`; no count when there are none or gitmoot gave none.
    private var verdict: String {
        guard let findings = review.findings, findings > 0 else { return statusWord }
        return "\(statusWord) · \(findings) \(findings == 1 ? "finding" : "findings")"
    }

    private var spoken: String {
        [review.chatTitle, placeWords, review.isFinished ? verdict.replacingOccurrences(of: " · ", with: ", ") : statusWord]
            .joined(separator: ", ")
    }
}

private extension TranscriptCiTone {
    var statusDot: StatusDot.Status {
        switch self {
        case .idle: return .idle
        case .working: return .working
        case .waiting: return .waiting
        case .done: return .done
        case .died: return .died
        }
    }
}

/// One PR or workflow run in the chat's CI Checks card: its target, subtitle/counts, and
/// ticking elapsed time (for queued/running targets) or finished outcome. Equatable on what
/// it draws, like `ChatReviewRow`.
private struct ChatCiCheckRow: View, Equatable {
    let check: TranscriptCiCheck
    let isActivelyChecking: Bool
    /// Tapping opens its detail sheet (owner only).
    let opens: Bool
    let onOpen: () -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: ChatCiCheckRow, rhs: ChatCiCheckRow) -> Bool {
        lhs.check == rhs.check
            && lhs.isActivelyChecking == rhs.isActivelyChecking
            && lhs.opens == rhs.opens
    }

    var body: some View {
        let display = check.displayState(isActivelyChecking: isActivelyChecking)
        let spoken = TranscriptCiCheckPresentation.rowSpokenLabel(for: check,
                                                                  isActivelyChecking: isActivelyChecking)
        if opens {
            Button(action: onOpen) { content(display: display) }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityHint("Opens the check runs")
                .accessibilityIdentifier("chat-ci-check-row")
        } else {
            content(display: display)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(spoken)
                .accessibilityIdentifier("chat-ci-check-row")
        }
    }

    private func content(display: TranscriptCiCheckDisplayState) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            StatusDot(display.tone.statusDot, pulsing: display.tone.statusDot == .working)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                .frame(width: DesignTokens.Space.stackLarge)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(TranscriptCiCheckPresentation.rowTitle(for: check))
                    .font(Typography.app(DesignTokens.Text.PillName.size * textScale,
                                         DesignTokens.Text.PillName.weight))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                if let subtitle = TranscriptCiCheckPresentation.rowSubtitle(for: check) {
                    Text(subtitle)
                        .font(Typography.machine(DesignTokens.Text.CardSubtitle.size * textScale,
                                                 DesignTokens.Text.CardSubtitle.weight))
                        .foregroundStyle(Palette.textFaint)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: DesignTokens.Space.stackSmall)
            outcome(display: display)
                .font(Typography.machine(DesignTokens.Text.CardSubtitle.size * textScale,
                                         DesignTokens.Text.CardSubtitle.weight))
                .foregroundStyle(Palette.textFaint)
                .lineLimit(1)
            if opens {
                Image(systemName: "chevron.right")
                    .font(.system(size: DesignTokens.Text.TabLabel.size,
                                  weight: DesignTokens.Text.TabLabel.weight))
                    .foregroundStyle(Palette.textFaint)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func outcome(display: TranscriptCiCheckDisplayState) -> some View {
        if check.isInProgress {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                let elapsed = TranscriptCiCheckPresentation.rowActiveTrailingText(
                    for: check,
                    nowMs: nowMs,
                    isActivelyChecking: isActivelyChecking
                )
                Text(elapsed)
                    .monospacedDigit()
                    .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: elapsed)
                    .fixedSize()
            }
        } else {
            Text(display.rowLabel)
                .monospacedDigit()
                .fixedSize()
        }
    }
}

/// Live-updating detail sheet for a single CI check target (PR or workflow run).
/// Observes `ChatModel` by canonical `checkID` so transcript refreshes update rows in place
/// without dismissing the sheet or resetting its scroll position.
private struct ChatCiCheckSheet: View {
    let model: ChatModel
    let viewer: ChatViewer
    let guestTools: Bool
    let checkID: String
    @State private var lastKnown: TranscriptCiCheck

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(model: ChatModel, viewer: ChatViewer, guestTools: Bool = false, checkID: String, initialCheck: TranscriptCiCheck) {
        self.model = model
        self.viewer = viewer
        self.guestTools = guestTools
        self.checkID = checkID
        _lastKnown = State(initialValue: initialCheck)
    }

    var body: some View {
        let resolved = TranscriptCiCheckPresentation.resolveLiveCheck(
            id: checkID,
            in: model.ciChecks,
            lastKnown: lastKnown,
            activeColdIDs: model.activeColdCiCheckIDs
        )
        let check = resolved.check
        let rows = resolved.jobRows
        let checkURL = TranscriptCiAccessPolicy.externalURL(for: check.url, isGuest: viewer.isGuest, guestTools: guestTools)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                    summaryCard(resolved: resolved, checkURL: checkURL)
                    jobsCard(resolved: resolved, rows: rows)
                }
                .padding(DesignTokens.Space.screenInset)
                .frame(maxWidth: ChatStyle.columnWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(Palette.ground.ignoresSafeArea())
            .navigationTitle(TranscriptCiCheckPresentation.rowTitle(for: check))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("chat-ci-check-done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityIdentifier("chat-ci-check-sheet")
        .onChange(of: resolved.liveMatch) { _, updated in
            if let updated { lastKnown = updated }
        }
    }

    private func summaryCard(resolved: TranscriptCiLiveResolution, checkURL: URL?) -> some View {
        let check = resolved.check
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            if let title = check.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                Text(title)
                    .font(Typography.app(DesignTokens.Text.CardTitle.size * textScale,
                                         DesignTokens.Text.CardTitle.weight))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let metadata = TranscriptCiCheckPresentation.sheetMetadataLine(for: check) {
                Text(metadata)
                    .font(Typography.machine(DesignTokens.Text.CardSubtitle.size * textScale,
                                             DesignTokens.Text.CardSubtitle.weight))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
                StatusDot(resolved.tone.statusDot, pulsing: resolved.tone.statusDot == .working)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                Text(resolved.summaryText)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale,
                                         DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textDim)
                    .monospacedDigit()
                Spacer(minLength: DesignTokens.Space.stackMedium)
                if resolved.ticksLiveElapsed {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                        let elapsed = TranscriptCiCheckPresentation.activeElapsedText(
                            for: check,
                            nowMs: nowMs,
                            isActivelyChecking: resolved.isActivelyChecking
                        )
                        Text(elapsed)
                            .font(Typography.machine(DesignTokens.Text.CardSubtitle.size * textScale,
                                                     DesignTokens.Text.CardSubtitle.weight))
                            .foregroundStyle(Palette.textFaint)
                            .monospacedDigit()
                            .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: elapsed)
                    }
                }
            }
            if resolved.showLastKnownNotice {
                Text("Showing last-known results; status is unconfirmed.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale,
                                         DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textFaint)
            }
            if check.rateLimited {
                Text("GitHub polling is paused due to rate limits.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale,
                                         DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textFaint)
            }
            if !resolved.isLive {
                Text("No longer in recent checks.")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale,
                                         DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textFaint)
            }
            if let checkURL {
                Button { openURL(checkURL) } label: {
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        Text("Open on GitHub")
                            .font(Typography.app(DesignTokens.Text.PillName.size * textScale,
                                                 DesignTokens.Text.PillName.weight))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: DesignTokens.Text.BadgeCount.size,
                                          weight: DesignTokens.Text.BadgeCount.weight))
                    }
                    .foregroundStyle(Palette.brand)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat-ci-check-open-github")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignTokens.Space.stackLarge)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
    }

    private func jobsCard(resolved: TranscriptCiLiveResolution, rows: [TranscriptCiJobRow]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Text(resolved.jobsHeader)
                .font(Typography.machine(DesignTokens.Text.MicroLabel.size * textScale,
                                         DesignTokens.Text.MicroLabel.weight))
                .tracking(DesignTokens.Text.MicroLabel.tracking)
                .foregroundStyle(Palette.textFaint)
            if rows.isEmpty {
                Text(resolved.emptyJobsMessage)
                    .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale,
                                         DesignTokens.Text.PillDetail.weight))
                    .foregroundStyle(Palette.textFaint)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle()
                                .fill(Palette.hairlineQuiet)
                                .frame(height: DesignTokens.Size.hairline)
                                .padding(.vertical, DesignTokens.Space.stackMedium)
                        }
                        ChatCiJobRowView(row: row, isGuest: viewer.isGuest, guestTools: guestTools) { url in
                            openURL(url)
                        }
                        .equatable()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DesignTokens.Space.stackLarge)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
            .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
    }
}

private struct ChatCiJobRowView: View, Equatable {
    let row: TranscriptCiJobRow
    let isGuest: Bool
    var guestTools: Bool = false
    let onOpenURL: (URL) -> Void

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: ChatCiJobRowView, rhs: ChatCiJobRowView) -> Bool {
        lhs.row == rhs.row && lhs.isGuest == rhs.isGuest && lhs.guestTools == rhs.guestTools
    }

    var body: some View {
        let link = row.externalURL(isGuest: isGuest, guestTools: guestTools)
        if let link {
            Button { onOpenURL(link) } label: { content(hasLink: true) }
                .buttonStyle(.plain)
                .accessibilityLabel(row.spokenLabel(isGuest: isGuest, guestTools: guestTools))
                .accessibilityHint("Opens check on GitHub")
                .accessibilityIdentifier("chat-ci-job-row")
        } else {
            content(hasLink: false)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(row.spokenLabel(isGuest: isGuest, guestTools: guestTools))
                .accessibilityIdentifier("chat-ci-job-row")
        }
    }

    private func content(hasLink: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackMedium) {
            StatusDot(row.tone.statusDot, pulsing: row.tone.statusDot == .working)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                .frame(width: DesignTokens.Space.stackLarge)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(row.job.name)
                    .font(Typography.app(DesignTokens.Text.PillName.size * textScale,
                                         DesignTokens.Text.PillName.weight))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                statusLine
                    .font(Typography.machine(DesignTokens.Text.CardSubtitle.size * textScale,
                                             DesignTokens.Text.CardSubtitle.weight))
                    .foregroundStyle(Palette.textFaint)
                if let detail = row.detail {
                    Text(detail)
                        .font(Typography.machine(DesignTokens.Text.AccountLabel.size * textScale,
                                                 DesignTokens.Text.AccountLabel.weight))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DesignTokens.Space.stackMedium)
            if hasLink {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: DesignTokens.Text.BadgeCount.size,
                                  weight: DesignTokens.Text.BadgeCount.weight))
                    .foregroundStyle(Palette.brand)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var statusLine: some View {
        if row.ticksLiveElapsed {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let nowMs = UInt64(max(context.date.timeIntervalSince1970 * 1000, 0))
                let text = row.subtitle(nowMs: nowMs)
                Text(text)
                    .monospacedDigit()
                    .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: text)
            }
        } else {
            Text(row.subtitle())
                .monospacedDigit()
        }
    }
}

extension View {
    /// The chat's sheets (`ChatPresentation`), attached by the page that mounts the chat rather
    /// than by ChatView, so they stay presented while the chat is unmounted in the background.
    /// `presents`: the page shows this chat; once it stops (another pane, the Terminal), an
    /// open sheet closes, as it did with the ChatView that presented it.
    func chatSheets(client: HerdrClient, model: ChatModel, viewer: ChatViewer, presents: Bool,
                    guestTools: Bool = false, onOpenTerminal: @escaping () -> Void) -> some View {
        modifier(ChatSheets(client: client, model: model, presentation: model.presentation, viewer: viewer,
                            presents: presents, guestTools: guestTools, onOpenTerminal: onOpenTerminal))
    }
}

private struct ChatSheets: ViewModifier {
    let client: HerdrClient
    let model: ChatModel
    @ObservedObject var presentation: ChatPresentation
    let viewer: ChatViewer
    let presents: Bool
    let guestTools: Bool
    let onOpenTerminal: () -> Void
    @AppStorage(ChatTextSize.storageKey) private var chatFontSize = ChatTextSize.defaultPoints

    func body(content: Content) -> some View {
        content
            .sheet(item: $presentation.sheet) { sheet in
                sheetContent(sheet)
                    .environment(\.chatTextScale, CGFloat(chatFontSize / ChatTextSize.defaultPoints))
            }
            .coversChat(presentation.sheet != nil)
            .onChange(of: presents) { _, presents in
                if !presents { presentation.sheet = nil }
            }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: ChatPresentation.Sheet) -> some View {
        switch sheet {
        case .note(let note, let tsMs, let jobTitle):
            ChatNoteSheet(note: note, tsMs: tsMs, jobTitle: jobTitle, client: client, viewer: viewer)
        case .question(let id):
            ChatQuestionSheet(client: client, model: model, viewer: viewer, questionID: id) {
                presentation.sheet = nil
                onOpenTerminal()
            }
        case .selectText(let text):
            ChatSelectTextSheet(text: text.text)
        case .subagent(let subagent):
            ChatReadOnlySheet(client: client, target: model.target, source: .subagent(subagent))
        case .review(let review):
            ChatReadOnlySheet(client: client, target: model.target, source: .review(review))
        case .ciCheck(let id, let initial):
            ChatCiCheckSheet(model: model, viewer: viewer, guestTools: guestTools, checkID: id, initialCheck: initial)
        }
    }
}

/// A question opened from its card: the question, answerable, over the prompt it answers.
private struct ChatQuestionSheet: View {
    let client: HerdrClient
    let model: ChatModel
    let viewer: ChatViewer
    let questionID: String
    let onOpenTerminal: () -> Void
    @Environment(\.chatTextScale) private var textScale

    var body: some View {
        ChatContentSheet {
            if let turn = model.turns.first(where: { $0.items.contains(where: { $0.id == questionID }) }),
               let item = turn.items.first(where: { $0.id == questionID }),
               case .ask(let id, let ask, let pending) = item {
                VStack(alignment: .leading, spacing: 12) {
                    ChatAskCard(id: id, ask: ask, pending: pending, viewer: viewer,
                                answering: model.answeringAskID == id,
                                problem: model.answerProblem?.askID == id ? model.answerProblem : nil,
                                answersRefused: model.answersRefused,
                                canAnswer: model.answersQuestions,
                                onAnswer: { option in
                                    Task { await model.answer(client: client, askID: id, option: option) }
                                },
                                onDismiss: model.answersQuestions ? {
                                    Task { await model.dismissAsk(client: client, askID: id) }
                                } : nil,
                                onOpenTerminal: onOpenTerminal)
                    if case .user(let text, _, _) = turn.prompt?.kind, !text.isEmpty {
                        DisclosureGroup("Show context") { ChatMarkdownView(markdown: text).textSelection(.enabled) }
                            .font(Typography.app(14 * textScale))
                    }
                }
            } else {
                Text("This question is no longer available.")
            }
        }
        .accessibilityIdentifier("chat-question-sheet")
    }
}

/// A subagent's or a gitmoot review's conversation, read-only: the chat over its transcript
/// (`agent.transcript` with `subagent` or `review`), with no composer. It polls while the
/// subagent runs or the review is pending.
private struct ChatReadOnlySheet: View {
    enum Source {
        case subagent(TranscriptSubagent)
        case review(TranscriptReview)

        /// Whether the sheet follows its conversation. A review's always does while open: herdr
        /// can serve a finished run's last cached export while it refreshes the final one, so a
        /// single read could leave the verdict unread (herdrup-desktop #977 post-merge review).
        var live: Bool {
            switch self {
            case .subagent(let subagent): return subagent.status.isRunning
            case .review: return true
            }
        }

        var title: String {
            switch self {
            case .subagent(let subagent): return subagent.id
            case .review(let review):
                guard let pullRequest = review.pullRequest else { return "Gitmoot review" }
                return "Gitmoot review · PR #\(pullRequest)"
            }
        }

        /// The accessibility identifier stem: `chat-subagent` or `chat-gitmoot-review`.
        var identifier: String {
            switch self {
            case .subagent: return "chat-subagent"
            case .review: return "chat-gitmoot-review"
            }
        }

        @MainActor func model(target: String) -> ChatModel {
            switch self {
            case .subagent(let subagent): return ChatModel(target: target, subagent: subagent.id)
            case .review(let review): return ChatModel(target: target, review: review.runID)
            }
        }
    }

    let client: HerdrClient
    let source: Source
    @StateObject private var modelOwner: ChatModelOwner
    private var model: ChatModel { modelOwner.model }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    init(client: HerdrClient, target: String, source: Source) {
        self.client = client
        self.source = source
        _modelOwner = StateObject(wrappedValue: ChatModelOwner(source.model(target: target)))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Like the page's chat, not mounted in the background (`ScenePhase.mountsChat`):
                // the sheet stays open, its model keeps the conversation, and the chat mounts
                // again on return.
                if scenePhase.mountsChat {
                    ChatView(client: client, model: model, viewer: .owner, eventsPaneID: nil, isActive: true,
                             live: source.live, agentStatus: nil, ground: Palette.groundMachine,
                             onOpenTerminal: { dismiss() })
                } else {
                    Palette.groundMachine.ignoresSafeArea()
                }
                ChatListenSheetPlayer()
            }
            .background(Palette.groundMachine)
            .navigationTitle(source.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("\(source.identifier)-done")
                }
            }
        }
        .accessibilityIdentifier("\(source.identifier)-transcript")
        // Its own notes, questions and Select Text, above its background unmount too.
        .chatSheets(client: client, model: model, viewer: .owner, presents: true, onOpenTerminal: { dismiss() })
    }
}

/// The page that hosts the chat redraws on every composer keystroke, and builds ChatView
/// with closures that never compare equal; `.equatable()` with this comparison lets those
/// passes skip the chat. The model's changes, the environment and ChatView's own state still
/// redraw it. The closures are left out: they write the host's state, which they reach
/// through its storage, so the first ones stay current.
extension ChatView: Equatable {
    nonisolated static func == (lhs: ChatView, rhs: ChatView) -> Bool {
        MainActor.assumeIsolated {
            lhs.client === rhs.client
                && lhs.model === rhs.model
                && lhs.viewer == rhs.viewer
                && lhs.eventsPaneID == rhs.eventsPaneID
                && lhs.isActive == rhs.isActive
                && lhs.live == rhs.live
                && lhs.agentStatus == rhs.agentStatus
                && lhs.wakePhase == rhs.wakePhase
                && lhs.agentKind == rhs.agentKind
                && lhs.agentName == rhs.agentName
                && lhs.ground == rhs.ground
                && lhs.findRequest == rhs.findRequest
                && lhs.reportsSeenReplies == rhs.reportsSeenReplies
                && (lhs.onOpenFile == nil) == (rhs.onOpenFile == nil)
                && lhs.topInset == rhs.topInset
                && lhs.guestTools == rhs.guestTools
        }
    }
}

/// What a row's controls do. They change the chat's state (ChatView's), which comes back to
/// the row as its inputs; they never draw, so rows are compared without them.
private struct ChatRowActions {
    let toggle: (String) -> Void
    let toggleAgentMessage: (_ key: String, _ opening: Bool, _ loadID: String?) -> Void
    let toggleQuiet: (AgentQuietRow) -> Void
    let toggleAgentGroup: (AgentGroupRow) -> Void
    let toggleJobFold: (JobTimelineRow) -> Void
    let toggleHelper: (HelperTeamMember) -> Void
    /// The chat's own y under its floating header, where the text being read begins.
    let readingTop: CGFloat
    /// Something joined an open group above the text being read and moved it by this much.
    let readTextMoved: (_ shift: Double) -> Void
    let openNote: (TranscriptNote, UInt64) -> Void
    let openJobNote: (TranscriptNote, UInt64, String) -> Void
    let loadGitmootMessage: (_ id: String, _ automatic: Bool) -> Void
    let openQuestion: (String) -> Void
    let answer: (_ askID: String, _ option: String) -> Void
    /// Dismiss the pending ask (`agent.dismiss_ask`).
    let dismissAsk: (_ askID: String) -> Void
    let submitForm: (_ askID: String, _ draft: AskFormDraft) -> Void
    /// A form's review opened: from now on, bring its card's top (window coordinates) into
    /// view as it lays out, until the reader moves the chat (`ChatFormReveal`).
    let formReviewOpened: (CGRect) -> Void
    /// The open review's card laid out again.
    let formReviewLaidOut: (CGRect) -> Void
    /// Questions can be answered from this chat (not a subagent's read-only transcript).
    let canAnswer: Bool
    let openTerminal: () -> Void
    let selectText: (ChatSelectableText) -> Void
    /// A topic suggestion's Start (`agent.topics.accept_suggestion`, then the topic opens).
    let startSuggestion: (_ suggestionID: String) -> Void
    /// A topic suggestion's Not now (`agent.topics.dismiss_suggestion`).
    let dismissSuggestion: (_ suggestionID: String) -> Void
    /// Dismiss on the note under a suggestion that could not start.
    let clearSuggestionProblem: () -> Void
    /// Opens a topic by id; nil where this chat cannot open topics.
    let openTopic: ((String) -> Void)?
    /// Speaks an agent reply aloud via `ReplyListener`.
    let listen: (_ replyID: String, _ text: String) -> Void
    /// Shows or hides an interactive agent page inline under its reply card.
    let toggleInlinePage: (_ replyID: String, _ fileID: String) -> Void
    /// Keeps the chat scroll position steady when a running inline page changes height.
    let inlinePageHeightChanged: () -> Void
}

/// The widest a message of the owner gets.
func chatPromptBubbleMaxWidth(_ sizeClass: UserInterfaceSizeClass?) -> CGFloat {
    sizeClass == .regular ? 480 : 296
}

/// One line of the chat list, drawn from its inputs alone. `Equatable` over everything it
/// draws (`.equatable()` in ChatView), so a poll, a search keystroke or a toggle elsewhere
/// that leaves a row's inputs alone skips its body. Before, every ChatView pass re-ran every
/// row: hundreds of markdown parses and long-press menus on a long session.
private struct ChatRowView: View, Equatable {
    let row: ChatRow
    let viewer: ChatViewer
    let client: HerdrClient
    /// The pane is live (not a paused share), so active work steps may animate.
    let live: Bool
    /// True on `.work` rows when the user enabled "Show details"; false in simple view and on non-work rows.
    let showDetails: Bool
    /// The page's working snapshot — populated ONLY on a live `.work` row in simple view.
    let working: TranscriptWorking?
    /// This agent's own name (for `<agent> replied` / `<agent> to <role>` headers).
    let agentName: String
    /// Owner on a server advertising `gitmoot_message_show`; false for guests and older servers.
    let canLoadGitmootMessages: Bool
    /// Loaded full Gitmoot messages referenced by this row.
    let gitmootMessages: [String: GitmootMessage]
    let gitmootLoading: Set<String>
    let gitmootErrors: [String: String]
    /// This row's open thought, step list, step details, quiet fold and unfolded message keys.
    let expanded: Set<String>
    /// Resolved AI app client name for an owner-viewed MCP guest prompt; nil on all other rows.
    let guestAppName: String?
    /// On a helpers' card: how each helper is doing, by name, and whether they are this agent's own.
    let helperStates: [String: TranscriptSubagentStatus]
    let ownHelpers: Bool
    /// The prompt is one this device sent ("In transcript").
    let recorded: Bool
    /// The question's answer is on its way, or was refused.
    let answering: Bool
    let problem: ChatAnswerProblem?
    /// The guest's host refused guest answers: the question waits for the owner.
    let answersRefused: Bool
    /// A topic suggestion row's Start or Not now is on its way, or why it did not land.
    let suggestionBusy: Bool
    let suggestionProblem: String?
    /// The server's `ask_form` (nil until known), and a pending form's draft.
    let formsSupported: Bool?
    let formDraft: AskFormDraft?
    /// Inline reply image context — populated ONLY on assistant `.reply` rows.
    let replyImageContext: ChatReplyImageContext?
    /// The agent works and this is its last row: a reply with images may still be written.
    let replyIsGrowing: Bool
    /// True on the final assistant `.reply` row of a turn to show the compact Listen button.
    let showsListenButton: Bool
    /// File ID currently running inline under this reply row, or `nil`.
    let activeInlineFileID: String?
    /// Chat viewport height, populated only on the row showing an inline page.
    let inlineChatHeight: CGFloat
    /// The search's excerpts under the row. Without a hit the query and selection are left
    /// out too, so a search touches only the rows it finds.
    let hits: [TranscriptSearchHit]
    let query: String
    let selectedHitID: String?
    let highlighted: Bool
    /// Stagger index when this row just arrived while the chat is open; nil for initial/older/redrawn rows.
    /// Intentionally omitted from `==` so clearing it after arrival does not re-render settled rows.
    let arrivalOrder: Int?
    /// Stagger orders for newly arrived parts inside a row that already stood (omitted from `==`).
    let arrivedPartOrders: [String: Int]
    let actions: ChatRowActions

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatLinksFiles) private var chatLinksFiles

    /// Every drawing input; an input missing here is drawn stale. The actions only write
    /// state, and the environment (text size, size class) updates the row on its own.
    nonisolated static func == (lhs: ChatRowView, rhs: ChatRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.viewer == rhs.viewer
            && lhs.client === rhs.client
            && lhs.live == rhs.live
            && lhs.showDetails == rhs.showDetails
            && lhs.working == rhs.working
            && lhs.agentName == rhs.agentName
            && lhs.canLoadGitmootMessages == rhs.canLoadGitmootMessages
            && lhs.gitmootMessages == rhs.gitmootMessages
            && lhs.gitmootLoading == rhs.gitmootLoading
            && lhs.gitmootErrors == rhs.gitmootErrors
            && lhs.expanded == rhs.expanded
            && lhs.guestAppName == rhs.guestAppName
            && lhs.helperStates == rhs.helperStates
            && lhs.ownHelpers == rhs.ownHelpers
            && lhs.recorded == rhs.recorded
            && lhs.answering == rhs.answering
            && lhs.problem == rhs.problem
            && lhs.answersRefused == rhs.answersRefused
            && lhs.suggestionBusy == rhs.suggestionBusy
            && lhs.suggestionProblem == rhs.suggestionProblem
            && lhs.formsSupported == rhs.formsSupported
            && lhs.formDraft === rhs.formDraft
            && lhs.replyImageContext == rhs.replyImageContext
            && lhs.replyIsGrowing == rhs.replyIsGrowing
            && lhs.showsListenButton == rhs.showsListenButton
            && lhs.activeInlineFileID == rhs.activeInlineFileID
            && lhs.inlineChatHeight == rhs.inlineChatHeight
            && lhs.hits == rhs.hits
            && lhs.query == rhs.query
            && lhs.selectedHitID == rhs.selectedHitID
            && lhs.highlighted == rhs.highlighted
    }

    var body: some View {
        #if DEBUG
        let _ = ChatRowRenders.record()
        #endif
        VStack(alignment: .leading, spacing: 6) {
            rowView(row)
            ChatSearchResults(hits: hits, query: query, selectedID: selectedHitID)
        }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(Palette.brand.opacity(0.75), lineWidth: 1.5)
                .padding(-4)
                .opacity(highlighted ? 1 : 0)
                .allowsHitTesting(false)
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: highlighted)
    }

    private func toggle(_ key: String) {
        actions.toggle(key)
    }

    private func askCard(id: String, ask: TranscriptAsk, pending: TranscriptPendingAsk?) -> some View {
        ChatAskCard(id: id, ask: ask, pending: pending, viewer: viewer, answering: answering, problem: problem,
                    answersRefused: answersRefused, canAnswer: actions.canAnswer,
                    onAnswer: { option in actions.answer(id, option) },
                    onDismiss: actions.canAnswer ? { actions.dismissAsk(id) } : nil,
                    onOpenTerminal: actions.openTerminal)
    }

    @ViewBuilder
    private func rowView(_ row: ChatRow) -> some View {
        switch row {
        case .day(_, let ms):
            dayLabel(ms)
        case .prompt(let prompt):
            promptBubble(prompt)
        case .item(let item):
            itemView(item)
        case .agentMessages(let group):
            agentMessagesView(group)
        case .agentSent(let group):
            agentSentView(group)
        case .agentQuiet(let group):
            agentQuietView(group)
        case .agentGroup(let group):
            agentGroupView(group)
        case .outgoing(let message):
            outgoingBubble(message)
        case .mark(let suggestionID, let title):
            ChatTopicSuggestionMark(suggestionID: suggestionID, title: title)
        }
    }

    @ViewBuilder
    private func itemView(_ item: TranscriptItem) -> some View {
        switch item {
        case .work(let work):
            workView(work)
        case .reply(let replyID, let text, _):
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                ChatMarkdownView(markdown: text, parseImages: replyImageContext != nil)
                    .environment(\.chatReplyImageContext, replyImageContext)
                    .environment(\.chatReplyIsGrowing, replyIsGrowing)
                // Only the cards need the opener; its closure changes on every host update.
                if chatLinksFiles {
                    let replyFiles = ChatFile.extractFromReply(
                        text: text,
                        paneId: replyImageContext?.target ?? "",
                        hostId: ""
                    )
                    if !replyFiles.isEmpty {
                        ChatFileCardsList(
                            files: replyFiles,
                            activeInlineFileID: activeInlineFileID,
                            chatHeight: inlineChatHeight,
                            onToggleInline: { file in
                                actions.toggleInlinePage(replyID, file.id)
                            },
                            onInlineHeightChange: actions.inlinePageHeightChanged
                        )
                        .padding(.top, DesignTokens.Space.stackTight)
                    }
                }
                if showsListenButton {
                    ChatListenButton { actions.listen(replyID, text) }
                }
            }
            .modifier(ChatArrivalModifier(order: arrivalOrder, kind: .answer))
            .stableContextMenu { messageMenu(text, markdown: true, offersMarkdown: true, replyID: replyID) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat-reply")
        case .note(_, let tsMs, let note):
            noteCard(note, tsMs: tsMs)
        case .job(let job):
            ChatJobTimelineView(
                row: job,
                foldOpen: job.isFoldOpen(in: expanded),
                onToggleFold: { actions.toggleJobFold(job) },
                onOpenReport: { note, tsMs, title in actions.openJobNote(note, tsMs, title) }
            )
        case .team(let team):
            ChatHelperTeamView(team: team, states: helperStates, ownHelpers: ownHelpers, expanded: expanded,
                               onToggle: actions.toggleHelper) { messageMenu($0, markdown: true, offersMarkdown: true) }
        case .plan:
            EmptyView() // The current snapshot stays visible once at the conversation's end.
        case .ask(let id, let ask, let pending):
            if let form = ask.form ?? pending?.form, !form.fields.isEmpty {
                // A form's stepper is the whole question: no "Open question" sheet.
                ChatAskFormCard(ask: ask, form: form, pending: pending, viewer: viewer,
                                formsSupported: formsSupported, draft: formDraft, answering: answering,
                                problem: problem, answersRefused: answersRefused,
                                canAnswerHere: actions.canAnswer,
                                onSubmit: { if let formDraft { actions.submitForm(id, formDraft) } },
                                onOpenTerminal: actions.openTerminal,
                                onDismiss: { actions.dismissAsk(id) },
                                onReviewOpened: actions.formReviewOpened,
                                onReviewLaidOut: actions.formReviewLaidOut)
                    .frame(maxWidth: sizeClass == .regular ? 460 : .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    askCard(id: id, ask: ask, pending: pending)
                    if item.showsOpenQuestionAction {
                        Button("Open question") { actions.openQuestion(id) }
                            .font(Typography.app(13 * textScale))
                            .accessibilityIdentifier("chat-question-open")
                    }
                }
                .frame(maxWidth: sizeClass == .regular ? 520 : .infinity, alignment: .leading)
            }
        case .turnFailed(_, let status, let error):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if status == .aborted {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 12, weight: .semibold))
                } else {
                    StatusDot(.died)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
                }
                Text(status == .aborted ? "Stopped" : "Failed\(error.map { " · \($0)" } ?? "")")
                    .font(Typography.app(14 * textScale)).lineLimit(3)
            }
            .foregroundStyle(status == .aborted ? Palette.textFaint : Palette.text)
            .accessibilityIdentifier("chat-turn-failed")
        case .summary(_, let text, let tokensBefore, let tokensAfter):
            let label = TranscriptTokens.summaryLabel(text: text, tokensBefore: tokensBefore, tokensAfter: tokensAfter)
            HStack(spacing: 10) {
                Rectangle().fill(Palette.hairlineQuiet).frame(height: 1)
                Text(label).font(Typography.app(13 * textScale)).foregroundStyle(Palette.textFaint).fixedSize()
                Rectangle().fill(Palette.hairlineQuiet).frame(height: 1)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-compacted")
        case .topicSuggestion(let id, let suggestion):
            ChatTopicSuggestionCard(id: id, suggestion: suggestion, busy: suggestionBusy, problem: suggestionProblem,
                                    interactive: actions.canAnswer,
                                    onStart: { actions.startSuggestion(id) },
                                    onDismiss: { actions.dismissSuggestion(id) },
                                    onDismissProblem: actions.clearSuggestionProblem,
                                    onOpenTopic: actions.openTopic)
        case .relay(_, let relay):
            ChatRelayView(relay: relay)
                .stableContextMenu { messageMenu(relay.text, markdown: true, offersMarkdown: true) }
        }
    }

    // MARK: - Pieces

    private func dayLabel(_ ms: UInt64) -> some View {
        RelativeDayView {
            let (day, time) = ChatDay.label(ms: ms, now: GramDates.clockNow())
            (Text(day).font(Typography.app(13 * textScale, .semibold)) + Text(" " + time).font(Typography.app(13 * textScale)))
                .foregroundStyle(Palette.textFaint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .accessibilityIdentifier("chat-day")
        }
    }

    private var promptBubbleMaxWidth: CGFloat { chatPromptBubbleMaxWidth(sizeClass) }

    @ViewBuilder
    private func promptBubble(_ prompt: ChatPrompt) -> some View {
        let mcpMap: [String: String] = {
            guard let guestAppName,
                  case .guest(let rawName, .mcp)? = prompt.author else { return [:] }
            let trimmed = rawName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? [:] : [trimmed: guestAppName]
        }()
        if let header = GuestPromptPresentation.header(
            for: prompt.author,
            reader: viewer.guestPromptReader,
            mcpClientNames: mcpMap
        ) {
            guestPromptBubble(prompt, header: header)
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                if let attachment = prompt.attachment {
                    if !attachment.caption.isEmpty { promptText(attachment.caption) }
                    ChatAttachmentBundle(files: attachment.files, client: client, maxWidth: promptBubbleMaxWidth, bundleID: prompt.id)
                        .frame(maxWidth: promptBubbleMaxWidth, alignment: .trailing)
                } else {
                    promptText(prompt.text)
                }
                if recorded {
                    Text("In transcript").font(Typography.app(11 * textScale)).foregroundStyle(Palette.textFaint)
                        .padding(.trailing, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)
        }
    }

    private func guestPromptBubble(_ prompt: ChatPrompt, header: GuestPromptHeader) -> some View {
        let time = ChatNoteStyle.shortTime(prompt.tsMs)
        let maxWidth: CGFloat = sizeClass == .regular ? 560 : .infinity
        let isMcpForOwner: Bool = {
            guard viewer == .owner, case .guest(_, .mcp)? = prompt.author else { return false }
            return true
        }()
        return HStack(alignment: .bottom, spacing: DesignTokens.Space.stackMedium) {
            Circle()
                .fill(Palette.surfaceRaised)
                .overlay(
                    Text(verbatim: header.initial)
                        .font(Typography.app((30 * 0.46).rounded() * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                )
                .frame(width: 30, height: 30)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                guestSenderHeader(header, time: time)
                if let attachment = prompt.attachment {
                    if !attachment.caption.isEmpty {
                        guestBubbleText(attachment.caption, promptID: prompt.id, maxWidth: maxWidth)
                    }
                    ChatAttachmentBundle(
                        files: attachment.files,
                        client: client,
                        maxWidth: sizeClass == .regular ? 560 : promptBubbleMaxWidth,
                        bundleID: prompt.id
                    )
                    .frame(maxWidth: maxWidth, alignment: .leading)
                } else {
                    guestBubbleText(prompt.text, promptID: prompt.id, maxWidth: maxWidth)
                }
                if recorded {
                    Text("In transcript")
                        .font(Typography.app(11 * textScale))
                        .foregroundStyle(Palette.textFaint)
                        .padding(.leading, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-guest-bubble")
        .task(id: isMcpForOwner ? McpConnectRouter.shared.connectionsVersion : -1) {
            guard isMcpForOwner else { return }
            McpConnectRouter.shared.ensureGuestAppNamesLoaded()
        }
    }

    private func guestSenderHeader(_ header: GuestPromptHeader, time: String?) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: header.name)
                .font(Typography.app(12 * textScale, .semibold))
                .foregroundStyle(Palette.textDim)
                .lineLimit(1)
            if let how = header.how {
                Text(verbatim: how)
                    .font(Typography.app(12 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
            }
            if let time {
                Text(verbatim: time)
                    .font(Typography.app(12 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(header.accessibilityPrefix(time: time))
        .accessibilityIdentifier("chat-guest-sender")
    }

    private func guestBubbleText(_ text: String, promptID: String, maxWidth: CGFloat) -> some View {
        let key = "guest:\(promptID)"
        let isOpen = expanded.contains(key)
        let short = AgentMessages.foldedText(text)
        let shownFull = isOpen || !short.folded
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: DesignTokens.Radius.group,
            bottomLeadingRadius: 5,
            bottomTrailingRadius: DesignTokens.Radius.group,
            topTrailingRadius: DesignTokens.Radius.group,
            style: .continuous
        )
        return VStack(alignment: .leading, spacing: shownFull ? 4 : 0) {
            if shownFull {
                ChatInline.promptText(text, size: 16 * textScale, linkFiles: chatLinksFiles)
                    .foregroundStyle(Palette.text)
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: short.text)
                    .font(Typography.app(16 * textScale))
                    .foregroundStyle(Palette.text)
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if short.folded {
                Button {
                    actions.toggleAgentMessage(key, !isOpen, nil)
                } label: {
                    Text(isOpen ? "Show less" : "Show more")
                        .font(Typography.app(14 * textScale, .medium))
                        .foregroundStyle(Palette.textDim)
                        .frame(minHeight: shownFull ? 28 : 22, alignment: .leading)
                        .contentShape(.interaction, TouchTarget(dx: 14, dy: shownFull ? 8 : 11))
                }
                .buttonStyle(.plain)
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("chat-guest-more")
            }
        }
        .modifier(ChatBubbleFadeModifier(shownFull: shownFull))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .environment(\.chatInsideCard, true)
        .background(shape.fill(Palette.surface))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .stableContextMenu(previewCornerRadius: DesignTokens.Radius.group) { messageMenu(text, markdown: false) }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }

    private func promptText(_ text: String) -> some View {
        ChatInline.promptText(text, size: 16 * textScale, linkFiles: chatLinksFiles)
            .foregroundStyle(Palette.text)
            .lineSpacing(1)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.top, 9).padding(.bottom, 10)
            // Gram's bubble (`GramBubble`): a continuous `Radius.group` rectangle in the
            // agents' fill, with `BubbleTail` out of the bottom trailing corner.
            .background(RoundedRectangle(cornerRadius: GramBubble.radius, style: .continuous)
                .fill(GramBubble.inFill))
            .background(alignment: .bottomTrailing) {
                BubbleTail()
                    .fill(GramBubble.inFill)
                    .frame(width: 24, height: 22)
                    .scaleEffect(x: -1, y: 1)
                    .offset(x: 6)
                    .accessibilityHidden(true)
            }
            .stableContextMenu(previewCornerRadius: GramBubble.radius) { messageMenu(text, markdown: false) }
            .frame(maxWidth: promptBubbleMaxWidth, alignment: .trailing)
            .accessibilityIdentifier("chat-user-bubble")
    }

    /// A message's menu, on a long press (a right click on a Mac): Copy, Copy as Markdown on
    /// a reply, and Select Text. A `stableContextMenu`, never `.contextMenu`: this view
    /// redraws on every poll and stream event, which rebuilds an open SwiftUI menu (#437).
    /// Its entries are also the message's VoiceOver actions, so Copy needs no long press.
    /// `markdown`: the text is rendered markdown (a reply or a thought), so Copy and Select
    /// Text give it as read, without the syntax. Nothing is parsed until an entry is chosen.
    @MainActor @StableMenuBuilder
    private func messageMenu(
        _ text: String,
        markdown: Bool,
        offersMarkdown: Bool = false,
        replyID: String? = nil
    ) -> [StableMenuItem] {
        if let replyID {
            if SpeechDictator.activity.isBusy {
                StableMenuItem(disabled: "Listen", systemImage: "speaker.wave.2")
            } else {
                StableMenuItem("Listen", systemImage: "speaker.wave.2") {
                    actions.listen(replyID, text)
                }
            }
        }
        StableMenuItem("Copy", systemImage: "doc.on.doc") {
            ChatClipboard.write(markdown ? ChatMessageText.plain(text) : text)
        }
        if offersMarkdown {
            StableMenuItem("Copy as Markdown", systemImage: "chevron.left.forwardslash.chevron.right") {
                ChatClipboard.write(text)
            }
        }
        StableMenuItem("Select Text", systemImage: "selection.pin.in.out") {
            actions.selectText(ChatSelectableText(text: markdown ? ChatMessageText.readable(text) : AttributedString(text)))
        }
    }

    private func outgoingBubble(_ message: TranscriptOutgoingMessage) -> some View {
        let receipt: String
        switch message.state {
        case .sending: receipt = "Sending…"
        case .submitted: receipt = "Accepted by agent"
        case .unconfirmed: receipt = "Confirmation pending"
        case .notDelivered(let reason): receipt = "Not sent · \(reason)"
        case .previousSession: receipt = "Previous session · confirmation unavailable"
        case .notSeen: receipt = "Not seen in chat · check Terminal"
        }
        return VStack(alignment: .trailing, spacing: 4) {
            if !message.text.isEmpty { promptText(message.text) }
            if !message.files.isEmpty {
                ChatAttachmentBundle(files: message.files, client: client, maxWidth: promptBubbleMaxWidth, bundleID: message.id)
                    .frame(maxWidth: promptBubbleMaxWidth, alignment: .trailing)
            }
            Text(receipt).font(Typography.app(11 * textScale)).foregroundStyle(Palette.textFaint)
                .padding(.trailing, 6)
                // The server's answer cross-fades in place.
                .contentTransition(.opacity)
                .animation(ChatSendMotion.receipt, value: receipt)
                .accessibilityIdentifier("chat-send-receipt")
                .onChange(of: receipt) { _, receipt in
                    UIAccessibility.post(notification: .announcement, argument: receipt)
                }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
        .accessibilityIdentifier("chat-outgoing-message")
    }

    @ViewBuilder
    private func workView(_ work: TranscriptWork) -> some View {
        if !showDetails {
            simpleWorkView(work)
        } else {
            detailedWorkView(work)
        }
    }

    @ViewBuilder
    private func simpleWorkView(_ work: TranscriptWork) -> some View {
        let workKey = "w:" + work.id
        let thoughtKey = "t:" + work.id
        let workLive = live && work.live
        let summary = ActivityWords.summarize(work)
        let lineText = workLive ? ActivityWords.liveLabel(for: work, working: working) : summary.text
        let isOpen = expanded.contains(workKey)
        let hasThoughts = !work.thoughts.isEmpty
        if !lineText.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                Button { toggle(workKey) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackSmall) {
                        if workLive {
                            ChatWorkingWave(dotSize: 4, spacing: 3)
                                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
                        }
                        Text(lineText)
                            .font(Typography.app(13.5 * textScale))
                            .foregroundStyle(Palette.textDim)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        ChatFoldChevron(open: isOpen, color: Palette.textFaint)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(workLive && lineText != ActivityWords.workingLiveLabel
                                    ? "Working: \(lineText)" : lineText)
                .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                .accessibilityHint(isOpen ? "Collapses the steps" : "Opens the steps")
                .accessibilityIdentifier("chat-work-simple")

                if isOpen {
                    if !work.steps.isEmpty {
                        stepList(work.steps, workLive: workLive, compact: false)
                            .transition(AppMotion.opacityTransition)
                    }
                    if hasThoughts {
                        if !work.steps.isEmpty {
                            VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                                Button { toggle(thoughtKey) } label: {
                                    HStack(spacing: DesignTokens.Space.stackSmall) {
                                        ChatFoldChevron(open: expanded.contains(thoughtKey), color: Palette.textFaint)
                                        Text("Thought")
                                            .font(Typography.app(13.5 * textScale, .semibold))
                                            .foregroundStyle(Palette.textDim)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Thought")
                                .accessibilityHint(expanded.contains(thoughtKey) ? "Collapses the thought" : "Shows the whole thought")
                                .accessibilityIdentifier("chat-thought")
                                if expanded.contains(thoughtKey) {
                                    ChatMarkdownView(markdown: work.thoughts.joined(separator: "\n\n"), tone: .thought)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .stableContextMenu { messageMenu(work.thoughts.joined(separator: "\n\n"), markdown: true) }
                                        .padding(.vertical, DesignTokens.Space.stackTight)
                                        .padding(.leading, DesignTokens.Space.stackLarge)
                                        .overlay(alignment: .leading) { Rectangle().fill(Palette.hairlineQuiet).frame(width: 2) }
                                        .padding(.leading, 5)
                                        .transition(AppMotion.opacityTransition)
                                        .accessibilityIdentifier("chat-thought-open")
                                }
                            }
                            .padding(.leading, DesignTokens.Space.stackLarge)
                            .transition(AppMotion.opacityTransition)
                        } else {
                            ChatMarkdownView(markdown: work.thoughts.joined(separator: "\n\n"), tone: .thought)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .stableContextMenu { messageMenu(work.thoughts.joined(separator: "\n\n"), markdown: true) }
                                .padding(.vertical, DesignTokens.Space.stackTight)
                                .padding(.leading, DesignTokens.Space.stackLarge)
                                .overlay(alignment: .leading) { Rectangle().fill(Palette.hairlineQuiet).frame(width: 2) }
                                .padding(.leading, 5)
                                .transition(AppMotion.opacityTransition)
                                .accessibilityIdentifier("chat-thought-open")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func detailedWorkView(_ work: TranscriptWork) -> some View {
        let thoughtKey = "t:" + work.id
        let stepsKey = "s:" + work.id
        VStack(alignment: .leading, spacing: 10) {
            if let thought = work.latestThought {
                Button { toggle(thoughtKey) } label: {
                    HStack(spacing: 6) {
                        ChatFoldChevron(open: expanded.contains(thoughtKey), color: Palette.textFaint)
                        Text("Thought").font(Typography.app(14 * textScale, .semibold)).foregroundStyle(Palette.textDim)
                            .fixedSize()
                        if !expanded.contains(thoughtKey) {
                            ChatInline.text(ChatDay.firstSentence(thought), size: 14 * textScale)
                                .foregroundStyle(Palette.textFaint).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Thought: \(ChatDay.firstSentence(thought))")
                .accessibilityHint(expanded.contains(thoughtKey) ? "Collapses the thought" : "Shows the whole thought")
                .accessibilityIdentifier("chat-thought")
                if expanded.contains(thoughtKey) {
                    ChatMarkdownView(markdown: work.thoughts.joined(separator: "\n\n"), tone: .thought)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .stableContextMenu { messageMenu(work.thoughts.joined(separator: "\n\n"), markdown: true) }
                        .padding(.vertical, 2).padding(.leading, 12)
                        .overlay(alignment: .leading) { Rectangle().fill(Palette.hairlineQuiet).frame(width: 2) }
                        .padding(.leading, 5)
                        .transition(AppMotion.opacityTransition)
                        .accessibilityIdentifier("chat-thought-open")
                }
            }
            if !work.steps.isEmpty {
                Button { toggle(stepsKey) } label: {
                    HStack(spacing: 7) {
                        ChatFoldChevron(open: expanded.contains(stepsKey), color: Palette.textDim)
                        stepsSummary(work)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat-steps")
                if expanded.contains(stepsKey) {
                    stepList(work.steps, workLive: live && work.live, compact: false)
                        .transition(AppMotion.opacityTransition)
                } else {
                    let runningSteps = work.steps.filter { Self.showsCollapsedRunningStep($0, in: work, paneLive: live) }
                    if !runningSteps.isEmpty {
                        stepList(runningSteps, workLive: true, compact: true)
                            .transition(AppMotion.opacityTransition)
                    }
                }
            }
        }
    }

    /// Single source of truth for whether a step renders inline beneath a collapsed work summary
    /// (and therefore needs its detail toggle key forwarded by `ChatView.chatRow`).
    static func showsCollapsedRunningStep(_ step: TranscriptStepRow, in work: TranscriptWork, paneLive: Bool) -> Bool {
        paneLive && work.live && step.status == .running
    }

    private static func runningCommandPreview(_ detail: String?) -> String? {
        guard let detail else { return nil }
        var start = detail.startIndex
        while start < detail.endIndex {
            let lineEnd = detail[start...].firstIndex(where: \.isNewline) ?? detail.endIndex
            let trimmed = detail[start..<lineEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            guard lineEnd < detail.endIndex else { break }
            start = detail.index(after: lineEnd)
        }
        return nil
    }

    private func stepsSummary(_ work: TranscriptWork) -> some View {
        TimelineView(.periodic(from: .now, by: work.live ? 30 : 3600)) { context in
            let endMs = work.live ? UInt64(max(context.date.timeIntervalSince1970 * 1000, 0)) : work.endMs
            let duration = TranscriptDuration.format(ms: endMs > work.startMs ? endMs - work.startMs : 0)
            let count = work.steps.count == 1 ? "1 step" : "\(work.steps.count) steps"
            (Text("\(work.live ? "Working" : "Worked") for \(duration)").foregroundColor(Palette.textDim)
                + Text(" · \(count)").foregroundColor(Palette.textFaint))
                .font(Typography.app(14 * textScale))
                .lineLimit(1)
        }
    }

    private func stepList(_ steps: [TranscriptStepRow], workLive: Bool, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 5) {
            ForEach(steps) { step in
                stepRow(step, running: step.status == .running && workLive, compact: compact)
            }
        }
        .padding(.vertical, compact ? 2 : 1).padding(.leading, 12)
        .overlay(alignment: .leading) { Rectangle().fill(Palette.hairlineQuiet).frame(width: 2) }
        .padding(.leading, 5)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(compact ? "chat-steplist-running" : "chat-steplist")
    }

    private func stepRow(_ step: TranscriptStepRow, running: Bool, compact: Bool) -> some View {
        let detailKey = "d:" + step.id
        let detailOpen = expanded.contains(detailKey)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                if running {
                    ChatWorkingWave(dotSize: 4, spacing: 3)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
                } else {
                    Circle()
                        .fill(step.status == .error ? Palette.died : Palette.hairline)
                        .frame(width: 5, height: 5)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2.5 }
                }
                // The tool the agent ran, in the theme's accent, as the terminal titles it.
                if !step.tool.isEmpty {
                    Text(step.tool).font(Typography.machine(11.5 * textScale, .semibold))
                        .foregroundStyle(Color(hex: ChatPalette.current.toolTitle))
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: compact ? 0 : 46 * textScale, alignment: .leading)
                }
                Text(step.intent).font(Typography.app(13.5 * textScale))
                    .foregroundStyle(running ? Palette.textDim : Palette.textFaint)
                    .lineLimit(compact ? 1 : nil)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: !compact)
            }
            if detailOpen, let detail = step.detail, !detail.isEmpty {
                Text(detail).font(Typography.machine(11.5 * textScale)).foregroundStyle(Palette.textFaint)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.leading, running ? 22 : 12)
                    .transition(AppMotion.opacityTransition)
            } else if compact, let preview = Self.runningCommandPreview(step.detail), preview != step.intent {
                Text(preview).font(Typography.machine(11.5 * textScale)).foregroundStyle(Palette.textFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.leading, 22)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if step.detail != nil { toggle(detailKey) } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Self.stepLabel(step, running: running))
        .accessibilityIdentifier(compact ? "chat-step-running-preview" : running ? "chat-step-running" : "chat-step")
    }

    /// A step for VoiceOver: its tool, then what it did.
    static func stepLabel(_ step: TranscriptStepRow, running: Bool) -> String {
        let label = step.tool.isEmpty ? step.intent : "\(step.tool), \(step.intent)"
        return running ? "\(label), running" : label
    }

    @ViewBuilder
    private func noteCard(_ note: TranscriptNote, tsMs: UInt64) -> some View {
        if note.source == .asyncResult || note.source == .other {
            quietLine(note, tsMs: tsMs)
        } else {
            Button { actions.openNote(note, tsMs) } label: {
                HStack(spacing: 10) {
                    Image(systemName: ChatNoteStyle.icon(note.source))
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(Palette.textDim)
                        .frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.tile).fill(Palette.surfaceRaised))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ChatNoteStyle.kicker(note, tsMs: tsMs))
                            .font(Typography.machine(10.5 * textScale, .semibold)).tracking(1.2)
                            .foregroundStyle(Palette.textFaint).lineLimit(1)
                        Text(note.heading).font(Typography.app(14.5 * textScale)).foregroundStyle(Palette.text).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textFaint)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
                .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ChatNoteStyle.accessibilityLabel(note))
            .accessibilityHint("Opens the full message")
            .accessibilityIdentifier("chat-note")
        }
    }

    /// A finished background job, or a notice only the agent needed: one quiet neutral line; a press
    /// opens its text.
    private func quietLine(_ note: TranscriptNote, tsMs: UInt64) -> some View {
        let job = note.source == .asyncResult ? AgentMessages.jobWords(for: note) : nil
        let text = job?.text ?? note.heading
        let icon: String
        switch job?.state {
        case .finished: icon = "checkmark"
        case .failed: icon = "xmark"
        case .ended: icon = "minus"
        case nil: icon = "info.circle"
        }
        let time = ChatNoteStyle.shortTime(tsMs)
        let spoken = time.map { "\(text), \($0)" } ?? text
        return Button { actions.openNote(note, tsMs) } label: {
            HStack(spacing: DesignTokens.Space.stackSmall) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .accessibilityHidden(true)
                Text(text)
                    .font(Typography.app(14 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let time {
                    Text(time)
                        .font(Typography.app(14 * textScale))
                        .foregroundStyle(Palette.textDim)
                        .monospacedDigit()
                        .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The press keeps its 44 points; the line itself stands as close as the ones around it.
        .padding(.vertical, -6)
        .accessibilityLabel(spoken)
        .accessibilityHint(job == nil ? "Opens the full message" : "Opens the background job output")
        .accessibilityIdentifier(job == nil ? "chat-note" : "chat-job")
    }

    // MARK: - Agent message bubbles (design A1)

    private func resolvedSender(raw: String, messageID: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if !messageID.isEmpty,
           let loadedFrom = gitmootMessages[messageID]?.from.trimmingCharacters(in: .whitespacesAndNewlines),
           !loadedFrom.isEmpty {
            return loadedFrom
        }
        return ""
    }

    private func identifiedMessages(
        _ messages: [AgentIncomingMessage],
        noteID: String
    ) -> [(id: String, index: Int, message: AgentIncomingMessage)] {
        var seen: [String: Int] = [:]
        return messages.enumerated().map { index, message in
            let base = message.id.isEmpty ? "\(noteID):m:\(index)" : message.id
            let count = seen[base, default: 0]
            seen[base] = count + 1
            let uniqueID = count == 0 ? base : "\(base)#\(count)"
            return (id: uniqueID, index: index, message: message)
        }
    }

    private func agentGroupView(_ group: AgentGroupRow) -> some View {
        let isOpen = group.isOpen(in: expanded)
        let words = AgentMessages.groupWords(for: group, own: agentName) { message in
            let senderRaw = resolvedSender(raw: message.from, messageID: message.id)
            return AgentMessages.shownName(senderRaw)
        }
        let faces = Array(words.faces.prefix(3))
        let spokenWords = words.count.isEmpty ? words.who : "\(words.count) \(words.who)"
        let stateWord = isOpen ? "expanded" : "collapsed"
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Button { actions.toggleAgentGroup(group) } label: {
                HStack(spacing: DesignTokens.Space.stackMedium) {
                    if !faces.isEmpty {
                        HStack(spacing: -6) {
                            ForEach(Array(faces.enumerated()), id: \.offset) { _, name in
                                AgentAvatarView(agentMessageSender: name, size: 22)
                                    .overlay(Circle().stroke(Palette.groundMachine, lineWidth: 2))
                            }
                        }
                        .accessibilityHidden(true)
                    }
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        if !words.count.isEmpty {
                            Text(words.count)
                                .font(Typography.app(14 * textScale, .semibold))
                                .foregroundStyle(Palette.text)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)
                        }
                        Text(words.who)
                            .font(Typography.app(14 * textScale))
                            .foregroundStyle(Palette.textDim)
                            .lineLimit(words.count.isEmpty ? 2 : 1)
                            .truncationMode(.tail)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.textDim)
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                        .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: isOpen)
                        .accessibilityHidden(true)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(spokenWords), \(stateWord)")
            .accessibilityHint(isOpen ? "Hides agent messages" : "Shows agent messages")
            .accessibilityIdentifier("chat-agent-group-toggle")

            if isOpen {
                let spacing = DesignTokens.Space.stackMedium, readingTop = Double(actions.readingTop)
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(group.rows) { part in
                        Group {
                            switch part {
                            case .messages(let row):
                                agentMessagesView(row, inGroup: true)
                            case .sent(let row):
                                agentSentView(row, inGroup: true)
                            case .quiet(let row):
                                agentQuietLinesView(row)
                            }
                        }
                        .modifier(AgentFoldPlaceModifier(place: { proxy in
                            let frame = proxy.frame(in: .named(ChatView.scrollSpace))
                            return .part(topInGroup: Double(proxy.frame(in: .named("agent-group")).minY),
                                         minY: Double(frame.minY), maxY: Double(frame.maxY),
                                         spacing: Double(spacing), readingTop: readingTop)
                        }, moved: holdReadText))
                        .id("part:" + part.id)
                    }
                }
                .coordinateSpace(name: "agent-group")
                .clipped()
                .modifier(ChatBubbleFadeModifier(shownFull: isOpen))
                .modifier(AgentFoldPlaceModifier(place: { proxy in
                    .group(height: Double(proxy.size.height),
                           maxY: Double(proxy.frame(in: .named(ChatView.scrollSpace)).maxY), readingTop: readingTop)
                }, moved: holdReadText))
            }
        }
        .modifier(ChatArrivalModifier(order: arrivalOrder, kind: .message))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-agent-group")
    }

    private func holdReadText(_ shift: Double) {
        if shift != 0 { actions.readTextMoved(shift) }
    }

    private func agentQuietLinesView(_ group: AgentQuietRow) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            ForEach(group.items) { item in
                let senderRaw = resolvedSender(raw: item.message.from, messageID: item.message.id)
                let displayFrom = AgentMessages.shownName(senderRaw)
                HStack(alignment: .bottom, spacing: DesignTokens.Space.stackMedium) {
                    AgentAvatarView(agentMessageSender: displayFrom, size: 20)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        agentSenderHeader(from: displayFrom, tsMs: item.tsMs, note: item.note)
                        agentBubble(
                            id: item.message.id,
                            from: senderRaw,
                            text: item.message.text,
                            truncated: item.message.truncated,
                            isOwn: false,
                            isQuiet: true,
                            isLastInStack: true
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func agentMessagesView(_ group: AgentMessagesRow, inGroup: Bool = false) -> some View {
        let rowArrivalOrder = inGroup ? nil : arrivalOrder
        var lineIndex = 0
        let indexedExchanges: [(
            index: Int,
            lineBase: Int,
            exchange: AgentMessageExchange,
            bubbleKeys: [String],
            answerKeys: [String]
        )] = zip(group.exchanges, AgentMessages.partKeys(in: group)).enumerated().map { idx, pair in
            let (exchange, keys) = pair
            let base = lineIndex
            lineIndex += 1 + exchange.answers.count
            return (idx, base, exchange, keys.bubbles, keys.answers)
        }
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            ForEach(indexedExchanges, id: \.exchange.id) { entry in
                let exchange = entry.exchange
                let isGoesOn = entry.index == 0 && group.goesOn
                let senderRaw = resolvedSender(raw: exchange.from, messageID: exchange.messages.first?.id ?? "")
                let displayFrom = AgentMessages.shownName(senderRaw)
                let bubbles = identifiedMessages(exchange.messages, noteID: group.id)
                // If the whole row just arrived, animate the line as one piece. If the row already
                // stood, only animate a line when every bubble in it is new; a bubble that moved to
                // its own line because an earlier message was answered stays still.
                let allBubblesNew = rowArrivalOrder == nil
                    && !entry.bubbleKeys.isEmpty
                    && entry.bubbleKeys.allSatisfy { arrivedPartOrders[$0] != nil }
                let lineOrder: Int? = rowArrivalOrder.map { $0 + entry.lineBase }
                    ?? (allBubblesNew ? entry.bubbleKeys.compactMap { arrivedPartOrders[$0] }.min() : nil)
                HStack(alignment: .bottom, spacing: DesignTokens.Space.stackMedium) {
                    if isGoesOn {
                        Color.clear
                            .frame(width: 30, height: 30)
                            .accessibilityHidden(true)
                    } else {
                        AgentAvatarView(agentMessageSender: displayFrom, size: 30)
                            .accessibilityHidden(true)
                            .modifier(ChatArrivalModifier(order: lineOrder, kind: .avatar))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if !isGoesOn {
                            agentSenderHeader(from: displayFrom, tsMs: group.tsMs, note: group.note)
                        }
                        ForEach(bubbles, id: \.id) { item in
                            let msgFrom = resolvedSender(raw: item.message.from, messageID: item.message.id)
                            let bubbleOrder: Int? = lineOrder == nil && item.index < entry.bubbleKeys.count
                                ? arrivedPartOrders[entry.bubbleKeys[item.index]]
                                : nil
                            agentBubble(
                                id: item.message.id,
                                from: msgFrom,
                                text: item.message.text,
                                truncated: item.message.truncated,
                                isOwn: false,
                                isQuiet: false,
                                isLastInStack: item.index == exchange.messages.count - 1,
                                voiceOverSender: isGoesOn ? displayFrom : nil
                            )
                            .modifier(ChatArrivalModifier(order: bubbleOrder, kind: .message))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(ChatArrivalModifier(order: lineOrder, kind: .message))
                }
                ForEach(Array(exchange.answers.enumerated()), id: \.element.id) { ansIndex, answer in
                    let answerOrder: Int? = rowArrivalOrder.map { $0 + entry.lineBase + 1 + ansIndex }
                        ?? (ansIndex < entry.answerKeys.count ? arrivedPartOrders[entry.answerKeys[ansIndex]] : nil)
                    agentSentItemView(
                        answer,
                        under: true,
                        arrivalOrder: answerOrder
                    )
                }
            }
        }
        .padding(.top, group.goesOn ? -6 : 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-agent-messages")
    }

    private func agentSentView(_ group: AgentSentRow, inGroup: Bool = false) -> some View {
        let rowArrivalOrder = inGroup ? nil : arrivalOrder
        let keyedItems: [(index: Int, key: String, item: AgentSentMessageItem)] =
            zip(group.items, AgentMessages.partKeys(in: group)).enumerated().map { ($0, $1.1, $1.0) }
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            ForEach(keyedItems, id: \.item.id) { entry in
                let itemOrder = rowArrivalOrder.map { $0 + entry.index } ?? arrivedPartOrders[entry.key]
                agentSentItemView(entry.item, under: false, arrivalOrder: itemOrder)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-agent-sent")
    }

    private func agentSentItemView(_ item: AgentSentMessageItem, under: Bool, arrivalOrder: Int? = nil) -> some View {
        let header = under ? "\(agentName) replied" : "\(agentName) to \(item.to)"
        let time = ChatNoteStyle.shortTime(item.tsMs)
        return HStack(alignment: .bottom, spacing: DesignTokens.Space.stackMedium) {
            AgentAvatarView(agentMessageSender: agentName, size: 22)
                .accessibilityHidden(true)
                .modifier(ChatArrivalModifier(order: arrivalOrder, kind: .avatar))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(header)
                        .font(Typography.app(12 * textScale, .semibold))
                        .foregroundStyle(Palette.textDim)
                    if let time {
                        Text(time)
                            .font(Typography.app(12 * textScale))
                            .foregroundStyle(Palette.textDim)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 2)
                agentBubble(
                    id: item.id,
                    from: agentName,
                    text: item.text,
                    truncated: item.textTruncated,
                    isOwn: true,
                    isQuiet: false,
                    isLastInStack: true
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ChatArrivalModifier(order: arrivalOrder, kind: .message))
        }
        .padding(.leading, under ? 38 : 0)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(under ? "chat-agent-reply" : "chat-agent-sent-item")
    }

    private func agentQuietView(_ group: AgentQuietRow) -> some View {
        let isOpen = group.isOpen(in: expanded)
        let summary = AgentMessages.quietSummary(for: group.items) { item in
            let senderRaw = resolvedSender(raw: item.message.from, messageID: item.message.id)
            return AgentMessages.shownName(senderRaw)
        }
        let uniqueFaces: [String] = {
            var seen = Set<String>()
            var result: [String] = []
            for item in group.items {
                let senderRaw = resolvedSender(raw: item.message.from, messageID: item.message.id)
                let name = AgentMessages.shownName(senderRaw)
                if seen.insert(name).inserted {
                    result.append(name)
                    if result.count == 3 { break }
                }
            }
            return result
        }()
        return VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            Button { actions.toggleQuiet(group) } label: {
                HStack(spacing: 7) {
                    HStack(spacing: -6) {
                        ForEach(uniqueFaces, id: \.self) { name in
                            AgentAvatarView(agentMessageSender: name, size: 20)
                                .overlay(Circle().stroke(Palette.groundMachine, lineWidth: 2))
                        }
                    }
                    .accessibilityHidden(true)
                    Text(summary)
                        .font(Typography.app(14 * textScale))
                        .foregroundStyle(Palette.textDim)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.textDim)
                        .rotationEffect(.degrees(isOpen ? 180 : 0))
                        .animation(AgentFolderMotion.chevron(reduceMotion: reduceMotion), value: isOpen)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .contentShape(.interaction, TouchTarget(dy: 4))
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityLabel(summary)
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            .accessibilityHint(isOpen ? "Hides quiet updates" : "Shows quiet updates")
            .accessibilityIdentifier("chat-quiet-toggle")

            if isOpen { agentQuietLinesView(group) }
        }
        .modifier(ChatArrivalModifier(order: arrivalOrder, kind: .message))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-quiet")
    }

    private func agentSenderHeader(from: String, tsMs: UInt64, note: TranscriptNote) -> some View {
        let time = ChatNoteStyle.shortTime(tsMs)
        return Button { actions.openNote(note, tsMs) } label: {
            HStack(spacing: 4) {
                Text(from)
                    .font(Typography.app(12 * textScale, .semibold))
                    .foregroundStyle(Palette.textDim)
                if let time {
                    Text(time)
                        .font(Typography.app(12 * textScale))
                        .foregroundStyle(Palette.textDim)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(time.map { "\(from), \($0)" } ?? from)
        .accessibilityHint("Opens the whole thread")
        .accessibilityIdentifier("chat-agent-sender")
    }

    @ViewBuilder
    private func agentBubble(
        id: String,
        from: String,
        text: String?,
        truncated: Bool,
        isOwn: Bool,
        isQuiet: Bool,
        isLastInStack: Bool,
        voiceOverSender: String? = nil
    ) -> some View {
        let key = "msg:\(id.isEmpty ? (text ?? "") : id)"
        let isOpen = expanded.contains(key)
        let isBusy = !id.isEmpty && gitmootLoading.contains(id)
        let errorText = !id.isEmpty ? gitmootErrors[id] : nil
        let rawWhole: String? = {
            if !id.isEmpty, let loaded = gitmootMessages[id]?.message { return loaded }
            if !truncated { return text }
            return nil
        }()
        let full = rawWhole.map { AgentMessages.stripSenderPrefix($0, from: from) }
        let previewSource = full ?? text.map { AgentMessages.stripSenderPrefix($0, from: from) } ?? ""
        let said = AgentMessages.withoutMark(previewSource)
        let short = AgentMessages.foldedText(said.text)
        let cut = short.folded || full == nil
        let shownFull = full != nil && (isOpen || !cut)
        let showsToggle = cut && (full != nil || (canLoadGitmootMessages && !id.isEmpty))
        let noteText: String? = {
            if let errorText, !errorText.isEmpty { return errorText }
            if short.text.isEmpty && said.mark == nil && !showsToggle && !isBusy {
                return "This message cannot be shown here."
            }
            return nil
        }()
        let fontSize: CGFloat = (isQuiet ? 14 : 15) * textScale
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: DesignTokens.Radius.group,
            bottomLeadingRadius: isLastInStack ? 5 : DesignTokens.Radius.group,
            bottomTrailingRadius: DesignTokens.Radius.group,
            topTrailingRadius: DesignTokens.Radius.group,
            style: .continuous
        )

        let bubbleContent = VStack(alignment: .leading, spacing: 4) {
            if let mark = said.mark {
                Text(mark)
                    .font(Typography.app(13 * textScale, .semibold))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-agent-mark")
            }

            VStack(alignment: .leading, spacing: shownFull ? 4 : 0) {
                if full != nil, shownFull {
                    if !said.text.isEmpty {
                        ChatMarkdownView(markdown: said.text, tone: isQuiet ? .context : .bubble, parseImages: false)
                            .textSelection(.enabled)
                    }
                } else if !short.text.isEmpty {
                    Text(short.text)
                        .font(Typography.app(fontSize))
                        .foregroundStyle(isQuiet ? Palette.textDim : Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if showsToggle {
                    let buttonTitle = isBusy ? "Loading…" : (isOpen && full != nil) ? "Show less" : short.text.isEmpty ? "Show message" : "Show more"
                    Button {
                        let opening = !(isOpen && full != nil)
                        let loadID = (opening && full == nil && !id.isEmpty) ? id : nil
                        actions.toggleAgentMessage(key, opening, loadID)
                    } label: {
                        Text(buttonTitle)
                            .font(Typography.app(14 * textScale, .medium))
                            .foregroundStyle(Palette.textDim)
                            .frame(minHeight: shownFull ? 28 : 22, alignment: .leading)
                            .contentShape(.interaction, TouchTarget(dx: 14, dy: shownFull ? 8 : 11))
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                    .accessibilityValue(isOpen && full != nil ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("chat-agent-more")
                }
            }
            .modifier(ChatBubbleFadeModifier(shownFull: shownFull))

            if let noteText {
                Text(noteText)
                    .font(Typography.app(14 * textScale))
                    .foregroundStyle(Palette.textDim)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-agent-note")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: sizeClass == .regular ? 560 : .infinity, alignment: .topLeading)
        .environment(\.chatInsideCard, true)
        .background(shape.fill(isOwn || isQuiet ? Color.clear : Palette.surface))
        .clipShape(shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .task(id: "\(id):\(canLoadGitmootMessages):\(isOpen)") {
            guard canLoadGitmootMessages, !id.isEmpty, full == nil else { return }
            if text == nil || isOpen {
                actions.loadGitmootMessage(id, true)
            }
        }

        if let voiceOverSender {
            bubbleContent
                .accessibilityElement(children: .contain)
                .accessibilityLabel(voiceOverSender)
        } else {
            bubbleContent
        }
    }
}

#if DEBUG
/// For the UI tests: how many times a `ChatRowView` body has run, so a test can hold the
/// chat to a render budget (`chat-row-renders`).
@MainActor
enum ChatRowRenders {
    private(set) static var count = 0
    static func record() { count += 1 }
}

/// The `chat-row-renders` probe: `ChatRowRenders.count` as its label and the terminal pages'
/// renders (`RosterRenderCounts.panes`) as its value, polled. Its own view and state, so the
/// poll re-renders this probe alone, never the chat whose rows it counts.
private struct ChatRowRenderProbe: View {
    @State private var count = 0
    @State private var pages = 0

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityIdentifier("chat-row-renders")
            .accessibilityValue(Text(verbatim: String(pages)))
            .accessibilityLabel(Text(verbatim: String(count)))
            .task {
                while !Task.isCancelled {
                    if ChatRowRenders.count != count { count = ChatRowRenders.count }
                    if RosterRenderCounts.panes != pages { pages = RosterRenderCounts.panes }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
    }
}
#endif

// MARK: - The question card

/// omp's `ask` question. Open and answerable: the options are buttons (the recommended
/// one, else the first, primary), for a guest as for the owner. A guest whose host refuses
/// guest answers (it withholds `answerable`, or refused one with `guest_forbidden`): the
/// options read-only with "Waiting for <owner> to answer". A question the chat cannot
/// answer goes to the Terminal. Answered: "You chose …".
struct ChatAskCard: View {
    let id: String
    let ask: TranscriptAsk
    let pending: TranscriptPendingAsk?
    let viewer: ChatViewer
    let answering: Bool
    let problem: ChatAnswerProblem?
    /// The guest's host refused guest answers (`ChatModel.answersRefused`).
    let answersRefused: Bool
    /// Questions can be answered from this chat (false in a topic or subagent transcript).
    let canAnswer: Bool
    let onAnswer: (String) -> Void
    /// Dismiss the pending ask (`agent.dismiss_ask`); shown only when herdr marks it
    /// `dismissable` for this caller. Nil in a read-only transcript.
    let onDismiss: (() -> Void)?
    let onOpenTerminal: () -> Void

    /// A guest who cannot answer: the question waits for the owner.
    private var waitingForOwner: String? {
        guard answersRefused, case .guest(_, let owner) = viewer else { return nil }
        return owner
    }

    private var question: TranscriptQuestion? { ask.questions.first }

    @Environment(\.chatTextScale) private var textScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum CardPhase: Equatable {
        case answered, open, unanswered
    }

    private var cardPhase: CardPhase {
        if ask.answer != nil { return .answered }
        if pending != nil { return .open }
        return .unanswered
    }

    var body: some View {
        ZStack {
            if let answer = ask.answer {
                answered(answer)
                    .transition(AppMotion.opacityTransition)
            } else if pending != nil {
                open
                    .transition(AppMotion.opacityTransition)
            } else {
                unanswered
                    .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: cardPhase)
        .onChange(of: cardPhase) { _, new in
            if new == .answered { AppHaptics.notification(.success) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-ask")
    }

    private var questionText: String {
        ask.questions.map(\.question).joined(separator: "\n")
    }

    private func answered(_ answer: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(questionText).font(Typography.app(14 * textScale, .medium)).foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(ChatStyle.ok)
                (Text(chooser).foregroundColor(Palette.textDim)
                    + Text(answer.joined(separator: ", ")).font(Typography.app(14.5 * textScale, .semibold)).foregroundColor(Palette.text))
                    .font(Typography.app(14.5 * textScale))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-ask-chosen")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(card)
    }

    /// Who the answer is credited to. A guest who may answer cannot tell whether they, the
    /// owner or another device chose, so the answer stands alone.
    private var chooser: String {
        switch viewer {
        case .owner: return "You chose "
        case .guest: return waitingForOwner.map { "\($0) chose " } ?? "Chosen: "
        }
    }

    private var isAnswerable: Bool {
        canAnswer && waitingForOwner == nil && pending?.answerable == true && question != nil
    }

    private var open: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(questionText).font(Typography.app(15 * textScale, .semibold)).foregroundStyle(Palette.text)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 10)
            let options = question?.options ?? []
            let primary = question?.recommended ?? 0
            VStack(spacing: 8) {
                ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                    if isAnswerable {
                        Button {
                            AppHaptics.selection()
                            onAnswer(option)
                        } label: {
                            optionLabel(option, primary: index == primary, readOnly: false)
                        }
                        .buttonStyle(AskOptionPressStyle(reduceMotion: reduceMotion))
                        .disabled(answering)
                        .accessibilityIdentifier("chat-ask-option-\(index)")
                    } else {
                        optionLabel(option, primary: false, readOnly: true)
                            .accessibilityIdentifier("chat-ask-option-\(index)")
                    }
                }
            }
            .opacity(answering ? 0.6 : 1)
            footer
            if let onDismiss, pending?.dismissable == true {
                dismissButton(onDismiss)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(card)
    }

    @ViewBuilder
    private var footer: some View {
        if let owner = waitingForOwner {
            HStack(spacing: 8) {
                StatusDot(.waiting)
                Text("WAITING FOR \(owner.uppercased()) TO ANSWER")
                    .font(Typography.machine(10.5 * textScale, .semibold)).tracking(1.2).foregroundStyle(Palette.waiting)
            }
            .padding(.top, 10)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-ask-waiting")
            // Dismiss still shows here: its refusal must too (herdrup#782).
            if let problem {
                Text(problem.message).font(Typography.app(13 * textScale)).foregroundStyle(Palette.waiting)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                    .accessibilityIdentifier("chat-ask-problem")
            }
        } else if let problem {
            VStack(alignment: .leading, spacing: 8) {
                Text(problem.message).font(Typography.app(13 * textScale)).foregroundStyle(Palette.waiting)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat-ask-problem")
                if problem.offersTerminal { terminalButton }
            }
            .padding(.top, 10)
        } else if !isAnswerable {
            // A multi-part or multi-select question: the chat shows it, the terminal answers it.
            VStack(alignment: .leading, spacing: 8) {
                if viewer.isGuest {
                    Text("This question needs the Terminal").font(Typography.app(13 * textScale))
                        .foregroundStyle(Palette.waiting)
                        .accessibilityIdentifier("chat-ask-needs-terminal")
                }
                terminalButton
            }
            .padding(.top, 10)
        }
    }

    /// "Dismiss": Esc on omp's dialog, so the ask ends cancelled. A plain capsule (all capsules,
    /// owner 2026-11-24), never a destructive colour.
    private func dismissButton(_ action: @escaping () -> Void) -> some View {
        Button("Dismiss", action: action)
            .buttonStyle(.capsule(.plain, textScale: textScale))
            .disabled(answering)
            .padding(.top, 8)
            .accessibilityIdentifier("chat.ask.dismiss")
    }

    private var terminalButton: some View {
        Button(action: onOpenTerminal) {
            HStack(spacing: 6) {
                Image(systemName: "terminal").font(.system(size: 12 * textScale, weight: .semibold))
                Text("Answer in Terminal")
            }
        }
        .buttonStyle(.capsule(textScale: textScale))
        .accessibilityIdentifier("chat-ask-terminal")
    }

    private var unanswered: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(questionText).font(Typography.app(14 * textScale, .medium)).foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            Text(ask.formStatus == .cancelled ? "Cancelled" : "Not answered")
                .font(Typography.app(13 * textScale)).foregroundStyle(Palette.textFaint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(card)
    }

    private func optionLabel(_ option: String, primary: Bool, readOnly: Bool) -> some View {
        Text(option)
            .font(Typography.app(15 * textScale, .medium))
            .foregroundStyle(readOnly ? Palette.textDim : primary ? Palette.ground : Palette.text)
            .lineSpacing(0.5)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(minHeight: 40)
            .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.selection)
                .fill(readOnly ? Color.clear : primary ? Palette.text : Palette.surfaceRaised))
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.selection)
                .strokeBorder(readOnly ? Palette.hairlineQuiet : Color.clear, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.selection))
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.card).fill(Palette.surface)
            .overlay(RoundedRectangle(cornerRadius: DesignTokens.Radius.card).strokeBorder(Palette.hairline, lineWidth: 1))
    }

    private struct AskOptionPressStyle: ButtonStyle {
        let reduceMotion: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion && AppMotion.allowed ? 0.985 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(AppMotion.press(reduceMotion: reduceMotion), value: configuration.isPressed)
        }
    }
}

// MARK: - Notes

enum ChatNoteStyle {
    static func icon(_ source: TranscriptNoteSource) -> String {
        switch source {
        case .gitmoot: return "envelope"
        case .asyncResult: return "tray.and.arrow.down"
        case .advisor: return "lightbulb"
        case .other: return "bell"
        }
    }

    static func sourceName(_ source: TranscriptNoteSource) -> String {
        switch source {
        case .gitmoot: return "Gitmoot"
        case .asyncResult: return "Background job"
        case .advisor: return "Advisor"
        case .other: return "Agent"
        }
    }

    /// "GITMOOT · 4:51 PM", as the mockup labels it; the sender goes after the title.
    static func kicker(_ note: TranscriptNote, tsMs: UInt64) -> String {
        let source = sourceName(note.source).uppercased()
        guard tsMs > 0 else { return source }
        let time = Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000)
            .formatted(date: .omitted, time: .shortened)
        return "\(source) · \(time.uppercased())"
    }

    static func shortTime(_ tsMs: UInt64) -> String? {
        guard tsMs > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000)
            .formatted(date: .omitted, time: .shortened)
    }

    static func accessibilityLabel(_ note: TranscriptNote) -> String {
        if note.source == .gitmoot {
            let parsed = GitmootNoteParser.parse(note)
            let sender = parsed.senderLabel(fallbackTitle: note.title)
            let count = parsed.messageCount > 1 ? ", \(parsed.messageCount) messages" : ""
            return "Gitmoot note from \(sender)\(count): \(parsed.cardExcerpt)"
        }
        return "\(sourceName(note.source)) note: \(note.title)"
    }
}

/// Session-scoped cache of full Gitmoot messages fetched via `gitmoot.message.show`.
/// Cleared by `GramView.Downloads.invalidate()` on sign-out and account removal.
final class GitmootMessageCache: @unchecked Sendable {
    static let shared = GitmootMessageCache()
    private let lock = NSLock()
    private var messages: [String: GitmootMessage] = [:]

    func message(for id: String) -> GitmootMessage? {
        lock.withLock { messages[id] }
    }

    func store(_ message: GitmootMessage, epoch: Int) {
        guard GramView.Downloads.currentEpoch == epoch else { return }
        lock.withLock {
            guard GramView.Downloads.currentEpoch == epoch else { return }
            messages[message.id] = message
        }
    }

    func removeAll() {
        lock.withLock { messages.removeAll() }
    }
}

#if DEBUG
extension GitmootMessageCache {
    func resetForUITest() {
        removeAll()
    }
}

/// UITestReset: the session's fetched Gitmoot messages go, as a relaunch forgets them (the
/// cache itself is private to this file).
enum GitmootMessagesForUITest {
    @MainActor static func reset() {
        GitmootMessageCache.shared.resetForUITest()
    }
}
#endif

/// The full text of a note card. Notes never notify; this is the only place they open.
/// Gitmoot notes open the 8B stacked-message sheet and fetch full message markdown via
/// `gitmoot.message.show` when the server advertises `gitmoot_message_show` (owner only).
private struct ChatNoteSheet: View {
    let note: TranscriptNote
    let tsMs: UInt64
    let jobTitle: String?
    let client: HerdrClient
    let viewer: ChatViewer
    @Environment(\.chatTextScale) private var textScale
    @State private var contextExpanded: Bool

    init(note: TranscriptNote, tsMs: UInt64, jobTitle: String? = nil, client: HerdrClient, viewer: ChatViewer) {
        self.note = note
        self.tsMs = tsMs
        self.jobTitle = jobTitle
        self.client = client
        self.viewer = viewer
        _contextExpanded = State(initialValue: note.source == .asyncResult || jobTitle != nil)
    }

    var body: some View {
        ChatContentSheet {
            if note.source == .gitmoot {
                GitmootNoteSheetBody(note: note, tsMs: tsMs, client: client, viewer: viewer)
            } else {
                let isJob = note.source == .asyncResult || jobTitle != nil
                let heading = jobTitle ?? note.heading
                let kicker: String = {
                    guard jobTitle != nil, note.source != .asyncResult else {
                        return ChatNoteStyle.kicker(note, tsMs: tsMs)
                    }
                    guard tsMs > 0 else { return "BACKGROUND JOB" }
                    let time = Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000)
                        .formatted(date: .omitted, time: .shortened)
                    return "BACKGROUND JOB · \(time.uppercased())"
                }()
                VStack(alignment: .leading, spacing: 10) {
                    Text(heading)
                        .font(Typography.app(18 * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(kicker)
                        .font(Typography.machine(10.5 * textScale, .semibold))
                        .foregroundStyle(Palette.textFaint)
                    DisclosureGroup("Show context", isExpanded: $contextExpanded) {
                        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                            if isJob, !note.title.isEmpty {
                                Text(note.title)
                                    .font(Typography.app(14 * textScale))
                                    .foregroundStyle(Palette.text)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                            ChatMarkdownView(markdown: note.body).textSelection(.enabled)
                        }
                    }
                    .font(Typography.app(14 * textScale))
                }
            }
        }
        .accessibilityIdentifier("chat-note-sheet")
    }
}

private struct GitmootNoteSheetBody: View {
    let note: TranscriptNote
    let tsMs: UInt64
    let client: HerdrClient
    let viewer: ChatViewer

    private enum MessageLoadState: Equatable {
        case loading
        case loaded(GitmootMessage)
        case fallback(String)
    }

    @State private var states: [String: MessageLoadState] = [:]
    @Environment(\.chatTextScale) private var textScale

    private var parsed: ParsedGitmootNote { GitmootNoteParser.parse(note) }

    private var sheetTitle: String {
        let count = parsed.messageCount
        if count > 1 { return "Gitmoot · \(count) messages" }
        if count == 1 { return "Gitmoot · 1 message" }
        return "Gitmoot"
    }

    var body: some View {
        let parsed = self.parsed
        let slots = parsed.resolvedMessages
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(sheetTitle)
                    .font(Typography.app(17 * textScale, .semibold))
                    .foregroundStyle(Palette.text)
                    .accessibilityIdentifier("chat-note-sheet-title")
                if let to = parsed.to, !to.isEmpty {
                    Text("to \(to)")
                        .font(Typography.machine(12 * textScale))
                        .foregroundStyle(Palette.textFaint)
                        .accessibilityIdentifier("chat-note-sheet-subtitle")
                }
            }

            Rectangle()
                .fill(Palette.hairlineQuiet)
                .frame(height: DesignTokens.Size.hairline)

            if slots.isEmpty {
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                    if let from = note.from, !from.isEmpty {
                        Text(from)
                            .font(Typography.app(14.5 * textScale, .semibold))
                            .foregroundStyle(Palette.text)
                    }
                    if !note.title.isEmpty {
                        Text(note.title)
                            .font(Typography.app(14 * textScale, .medium))
                            .foregroundStyle(Palette.textDim)
                    }
                    if !note.body.isEmpty {
                        ChatMarkdownView(markdown: note.body)
                            .textSelection(.enabled)
                    }
                }
            } else {
                ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                    if index > 0 {
                        Rectangle()
                            .fill(Palette.hairlineQuiet)
                            .frame(height: DesignTokens.Size.hairline)
                    }
                    messageSection(slot: slot, state: states[slot.id])
                }
            }
        }
        .task(id: note) {
            await loadMessages(parsed: parsed)
        }
    }

    @ViewBuilder
    private func messageSection(slot: GitmootNoteMessage, state: MessageLoadState?) -> some View {
        let loaded: GitmootMessage? = {
            if case .loaded(let msg) = state { return msg }
            return nil
        }()
        let sender = loaded?.from.isEmpty == false ? loaded!.from : (slot.from ?? note.from ?? "Gitmoot")
        let kind = loaded?.kind.isEmpty == false ? loaded!.kind : slot.kind
        let thread = loaded?.threadID ?? slot.thread
        let replyTo = loaded?.replyTo
        let receivedTime = formattedReceivedTime(loaded: loaded)

        VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.stackSmall) {
                    Text(sender)
                        .font(Typography.app(14.5 * textScale, .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)

                    if let kind, !kind.isEmpty {
                        Text(kind)
                            .font(Typography.machine(10.5 * textScale, .medium))
                            .foregroundStyle(Palette.textDim)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Palette.surfaceRaised))
                            .overlay(Capsule().strokeBorder(Palette.hairlineQuiet, lineWidth: DesignTokens.Size.hairline))
                    }
                }

                Text(idMetaLine(id: slot.id, thread: thread, replyTo: replyTo))
                    .font(Typography.machine(11 * textScale))
                    .foregroundStyle(Palette.textFaint)
                    .textSelection(.enabled)

                if let receivedTime {
                    Text(receivedTime)
                        .font(Typography.machine(11 * textScale))
                        .foregroundStyle(Palette.textFaint)
                        .monospacedDigit()
                        .lineLimit(1)
                        .accessibilityIdentifier("chat-note-time-\(slot.id)")
                }
            }

            switch state {
            case .loaded(let msg):
                let said = AgentMessages.withoutMark(msg.message)
                VStack(alignment: .leading, spacing: 4) {
                    if let mark = said.mark {
                        Text(mark)
                            .font(Typography.app(13 * textScale, .semibold))
                            .foregroundStyle(Palette.textDim)
                    }
                    if !said.text.isEmpty {
                        ChatMarkdownView(markdown: said.text)
                            .textSelection(.enabled)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("chat-note-message-\(slot.id)")

            case .loading:
                VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                    if !slot.excerpt.isEmpty {
                        ChatMarkdownView(markdown: slot.excerpt)
                            .opacity(0.65)
                    }
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        Spinner(label: "Loading full message")
                        Text("Loading full message…")
                            .font(Typography.app(12 * textScale))
                            .foregroundStyle(Palette.textFaint)
                    }
                }

            case .fallback(let reason):
                fallbackBody(slot: slot, reason: reason)

            case nil:
                if !slot.excerpt.isEmpty {
                    ChatMarkdownView(markdown: slot.excerpt)
                        .textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-note-entry-\(slot.id)")
    }

    private func formattedReceivedTime(loaded: GitmootMessage?) -> String? {
        let now = GramDates.clockNow()
        if let date = loaded?.createdAtDate {
            return GramDates.shortLabel(for: date, now: now)
        }
        if tsMs > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(tsMs) / 1000)
            return GramDates.shortLabel(for: date, now: now)
        }
        return nil
    }

    private func idMetaLine(id: String, thread: String?, replyTo: String?) -> String {
        var parts = ["#\(id)"]
        if let thread, !thread.isEmpty { parts.append("thread #\(thread)") }
        if let replyTo, !replyTo.isEmpty { parts.append("reply-to #\(replyTo)") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func fallbackBody(slot: GitmootNoteMessage, reason: String) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            if !slot.excerpt.isEmpty {
                ChatMarkdownView(markdown: slot.excerpt)
                    .textSelection(.enabled)
            } else if !note.body.isEmpty {
                ChatMarkdownView(markdown: note.body)
                    .textSelection(.enabled)
            }
            Text("Full message could not be loaded: \(reason)")
                .font(Typography.app(12 * textScale))
                .foregroundStyle(Palette.textFaint)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat-note-fallback-\(slot.id)")
        }
    }

    private func loadMessages(parsed: ParsedGitmootNote) async {
        let ids = parsed.messageIDs
        guard !ids.isEmpty else { return }

        // Guests never call gitmoot.message.show.
        if viewer.isGuest {
            for id in ids {
                states[id] = .fallback("Full Gitmoot messages are only available to the owner.")
            }
            return
        }

        // Hydrate from session cache first; collect uncached IDs.
        var toFetch: [String] = []
        for id in ids {
            if let cached = GitmootMessageCache.shared.message(for: id) {
                states[id] = .loaded(cached)
            } else {
                states[id] = .loading
                toFetch.append(id)
            }
        }
        guard !toFetch.isEmpty else { return }

        let supported = await client.advertisesGitmootMessageShow()
        guard !Task.isCancelled else { return }
        guard supported else {
            let reason = GitmootMessageError.unsupported.plainReason
            for id in toFetch {
                states[id] = .fallback(reason)
            }
            return
        }

        let epoch = GramView.Downloads.currentEpoch
        await withTaskGroup(of: (String, Result<GitmootMessage, Error>).self) { group in
            for id in toFetch {
                group.addTask {
                    do {
                        let msg = try await client.gitmootMessageShow(id: id)
                        return (id, .success(msg))
                    } catch {
                        return (id, .failure(error))
                    }
                }
            }
            for await (id, result) in group {
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let msg):
                    GitmootMessageCache.shared.store(msg, epoch: epoch)
                    states[id] = .loaded(msg)
                case .failure(let error):
                    if let gmError = error as? GitmootMessageError {
                        states[id] = .fallback(gmError.plainReason)
                    } else if let apiError = error as? APIError {
                        states[id] = .fallback(GitmootMessageError.from(apiError).plainReason)
                    } else {
                        states[id] = .fallback(error.localizedDescription)
                    }
                }
            }
        }
    }
}

// MARK: - Time

enum ChatDay {
    /// A separator before a prompt on a new day, or after an hour's quiet.
    static func needsSeparator(previousMs: UInt64?, ms: UInt64) -> Bool {
        guard let previousMs else { return true }
        let previous = Date(timeIntervalSince1970: TimeInterval(previousMs) / 1000)
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        if !Calendar.current.isDate(previous, inSameDayAs: date) { return true }
        return ms > previousMs && ms - previousMs >= 60 * 60 * 1000
    }

    /// ("Today", "2:05 PM"), ("Yesterday", …), a weekday this week, else the date.
    static func label(ms: UInt64, now: Date) -> (String, String) {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let time = date.formatted(date: .omitted, time: .shortened)
        switch RelativeCalendarDay.classify(date, relativeTo: now) {
        case .today: return ("Today", time)
        case .yesterday: return ("Yesterday", time)
        case .thisWeek: return (date.formatted(.dateTime.weekday(.wide)), time)
        case .thisYear: return (date.formatted(.dateTime.month(.abbreviated).day()), time)
        case .earlier: return (date.formatted(.dateTime.month(.abbreviated).day().year()), time)
        }
    }

    /// The collapsed thought line: its first sentence (the line truncates the rest).
    static func firstSentence(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        if let end = line.range(of: ". ") { return String(line[..<end.lowerBound]) + "." }
        return line
    }
}

// MARK: - Listen mini player

/// Listen under a reply, off while a dictation runs. A view of its own so that a dictation
/// starting or ending redraws this button and not the reply.
private struct ChatListenButton: View {
    let action: () -> Void
    @ObservedObject private var dictation = SpeechDictator.activity

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Space.stackTight) {
                Image(systemName: "speaker.wave.2")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, .medium))
                Text("Listen")
                    .font(Typography.app(DesignTokens.Text.PillDetail.size, .medium))
            }
            .foregroundStyle(Palette.textDim)
            .padding(.vertical, DesignTokens.Space.stackTight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(dictation.isBusy)
        .accessibilityLabel("Listen to reply")
        .accessibilityIdentifier("chat-listen")
    }
}

/// While a reply is being listened to in Chat, the composer card turns into its player (owner
/// chose proposal D, 2026-12-18): same place and shape, so nothing floats over the chat. The
/// composer stays mounted underneath, hidden, so its draft is kept; × stops and brings it back.
/// Observes only `ReplyListener.Activity`, which changes when listening starts or ends, so the
/// pane does not re-evaluate on every progress tick; the player observes the rest.
struct ChatListenComposerSwap<Composer: View>: View {
    private let enabled: Bool
    private let cardInsets: EdgeInsets
    private let onShow: () -> Void
    private let onOpenVoiceSettings: (() -> Void)?
    private let composer: Composer
    @ObservedObject private var activity = ReplyListener.shared.activity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var cardHeight: CGFloat = 0

    init(enabled: Bool, cardInsets: EdgeInsets, onShow: @escaping () -> Void,
         onOpenVoiceSettings: (() -> Void)? = nil,
         @ViewBuilder composer: () -> Composer) {
        self.enabled = enabled
        self.cardInsets = cardInsets
        self.onShow = onShow
        self.onOpenVoiceSettings = onOpenVoiceSettings
        self.composer = composer()
    }

    var body: some View {
        let playing = enabled && activity.isActive
        composer
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
            .opacity(playing ? 0 : 1)
            .allowsHitTesting(!playing)
            .accessibilityHidden(playing)
            .overlay(alignment: .bottom) {
                if playing {
                    ChatListenPlayerBar(
                        minHeight: max(0, cardHeight - cardInsets.top - cardInsets.bottom),
                        onOpenVoiceSettings: onOpenVoiceSettings
                    )
                    .padding(cardInsets)
                    .transition(AppMotion.opacityTransition)
                }
            }
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: playing)
            .onChange(of: playing) { _, now in if now { onShow() } }
    }
}

/// The player for a chat without a composer (a read-only sheet): under the conversation while
/// a reply is listened to. The page's own player is covered by the sheet.
private struct ChatListenSheetPlayer: View {
    @ObservedObject private var activity = ReplyListener.shared.activity

    var body: some View {
        if activity.isActive {
            ChatListenPlayerBar(minHeight: ComposerStyle.restingHeight, onOpenVoiceSettings: nil)
                .padding(.horizontal, DesignTokens.Space.stackLarge)
                .padding(.top, 4)
                .padding(.bottom, DesignTokens.Space.stackMedium)
                .conversationColumn()
        }
    }
}

/// The composer-shaped player: preparing, playing or paused, or failed with Retry and the
/// device voice. Observes `ReplyListener.shared` in isolation so playback progress ticks never
/// re-evaluate the chat transcript rows or the pane.
private struct ChatListenPlayerBar: View {
    let minHeight: CGFloat
    let onOpenVoiceSettings: (() -> Void)?
    @ObservedObject private var listener = ReplyListener.shared

    var body: some View {
        content
            .padding(.leading, ComposerStyle.surfacePadding)
            .padding(.trailing, ComposerStyle.surfacePadding + DesignTokens.Space.stackTight)
            .padding(.vertical, ComposerStyle.surfacePadding)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .fixedSize(horizontal: false, vertical: true)
            .composerSurface(focused: false)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("listen-player")
    }

    @ViewBuilder
    private var content: some View {
        switch listener.state {
        case .idle:
            EmptyView()
        case .preparing:
            HStack(spacing: DesignTokens.Space.stackMedium) {
                ProgressView()
                    .controlSize(.small)
                    .tint(Palette.textDim)
                Text("Preparing audio…")
                    .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                    .accessibilityIdentifier("listen-status")
                Spacer(minLength: DesignTokens.Space.stackMedium)
                stopButton
            }
        case .playing, .paused:
            HStack(spacing: DesignTokens.Space.stackMedium) {
                Button {
                    listener.togglePlayPause()
                } label: {
                    Image(systemName: listener.state == .playing ? "pause.fill" : "play.fill")
                        .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                        .foregroundStyle(Palette.surface)
                        .frame(width: ComposerStyle.actionSize, height: ComposerStyle.actionSize)
                        .background(Palette.text, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(listener.state == .playing ? "Pause" : "Play")
                .accessibilityIdentifier("listen-play-pause")

                VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                    HStack(spacing: DesignTokens.Space.stackSmall) {
                        Text(playbackStatusLabel)
                            .font(Typography.app(DesignTokens.Text.PillName.size, DesignTokens.Text.PillName.weight))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                            .accessibilityIdentifier("listen-status")
                        Spacer(minLength: 0)
                        if listener.durationSeconds > 0 {
                            Text("\(formatTime(listener.elapsedSeconds)) / \(formatTime(listener.durationSeconds))")
                                .font(Typography.machine(DesignTokens.Text.AccountLabel.size))
                                .foregroundStyle(Palette.textFaint)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }
                    ListenProgressBars(progress: listener.progress, seed: listener.activeMessageID ?? "")
                        .frame(height: 16)
                        .accessibilityHidden(true)
                }

                Button {
                    listener.cycleSpeed()
                } label: {
                    Text(ReplySpeechSpeed.label(for: listener.speed))
                        .font(Typography.machine(DesignTokens.Text.PillDetail.size, .semibold))
                        .foregroundStyle(Palette.textDim)
                        .padding(.horizontal, DesignTokens.Space.stackSmall)
                        .frame(minHeight: DesignTokens.Size.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Playback speed \(ReplySpeechSpeed.label(for: listener.speed))")
                .accessibilityIdentifier("listen-speed")

                stopButton
            }
        case .needsSetup:
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                HStack(alignment: .top, spacing: DesignTokens.Space.stackSmall) {
                    Text("To listen to replies, set up OpenRouter in Settings › Voice.")
                        .font(Typography.app(DesignTokens.Text.PillDetail.size))
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("listen-status")
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    stopButton
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DesignTokens.Space.stackLarge) {
                        setupNoticeActions
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                        setupNoticeActions
                    }
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
                HStack(alignment: .top, spacing: DesignTokens.Space.stackSmall) {
                    StatusDot(.died)
                        .padding(.top, DesignTokens.Space.stackTight)
                    Text(message)
                        .font(Typography.app(DesignTokens.Text.PillDetail.size))
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("listen-status")
                    Spacer(minLength: DesignTokens.Space.stackSmall)
                    stopButton
                }
                HStack(spacing: DesignTokens.Space.stackLarge) {
                    Button("Retry") {
                        listener.retry()
                    }
                    .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                    .foregroundStyle(Palette.brand)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("listen-retry")

                    Button("Use device voice") {
                        listener.useDeviceVoice()
                    }
                    .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                    .foregroundStyle(Palette.textDim)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("listen-device-voice")

                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private var setupNoticeActions: some View {
        if let onOpenVoiceSettings {
            Button("Open Voice settings") {
                listener.stop()
                onOpenVoiceSettings()
            }
            .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
            .foregroundStyle(Palette.brand)
            .buttonStyle(.plain)
            .accessibilityIdentifier("listen-open-voice-settings")
        }

        Button("Use device voice") {
            listener.useDeviceVoice()
        }
        .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
        .foregroundStyle(Palette.textDim)
        .buttonStyle(.plain)
        .accessibilityIdentifier("listen-device-voice")
    }

    private var playbackStatusLabel: String {
        let base = listener.state == .playing ? "Playing" : "Paused"
        return listener.usingDeviceVoice ? "\(base) · Device voice" : base
    }

    private var stopButton: some View {
        Button {
            listener.stop()
        } label: {
            Image(systemName: "xmark")
                .font(Typography.app(DesignTokens.Text.PillDetail.size, .semibold))
                .foregroundStyle(Palette.textDim)
                .frame(width: DesignTokens.Size.control, height: DesignTokens.Size.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop listening")
        .accessibilityIdentifier("listen-stop")
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }
}

/// Playback progress drawn as a row of bars: played bars in `text`, the rest faint. The bar
/// heights are a fixed pattern per reply (from its id), not the audio's loudness; they only
/// give the progress the look the owner picked.
private struct ListenProgressBars: View {
    let progress: Double
    let seed: String

    var body: some View {
        Canvas { context, size in
            let barWidth: CGFloat = 2
            let gap: CGFloat = 2
            let count = max(1, Int((size.width + gap) / (barWidth + gap)))
            let played = Int((Double(count) * min(1, max(0, progress))).rounded(.down))
            var state = Self.fnv1a(seed)
            for index in 0..<count {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let level = 0.3 + 0.7 * Double((state >> 33) % 1000) / 1000
                let height = max(3, size.height * level)
                let rect = CGRect(x: CGFloat(index) * (barWidth + gap), y: (size.height - height) / 2,
                                  width: barWidth, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1),
                             with: .color(index < played ? Palette.text : Palette.textFaint.opacity(0.6)))
            }
        }
    }

    private static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return hash
    }
}
