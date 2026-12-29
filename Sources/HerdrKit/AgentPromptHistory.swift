import Foundation

/// One user prompt from a single agent's conversation, shown in the per-agent prompt history
/// popover/sheet inside `ChatView` and tapped to jump straight to that prompt.
public struct AgentPromptHistoryItem: Identifiable, Equatable, Sendable {
    public var id: String { turnID }
    public let turnID: String
    public let excerpt: String
    public let startMs: UInt64
    public let author: TranscriptAuthor
    public let origin: TranscriptOrigin?
    public let replyPreview: String?

    public init(
        turnID: String,
        excerpt: String,
        startMs: UInt64,
        author: TranscriptAuthor = .owner,
        origin: TranscriptOrigin? = nil,
        replyPreview: String? = nil
    ) {
        self.turnID = turnID
        self.excerpt = excerpt
        self.startMs = startMs
        self.author = author
        self.origin = origin
        self.replyPreview = replyPreview
    }

    public static let maxExcerptLength = 160
    public static let maxReplyPreviewLength = 120

    /// Extracts user prompts from an agent's loaded `turns` (oldest first on input), returning
    /// them **newest first** for the per-agent prompt history sheet.
    ///
    /// - Skips promptless turns (e.g. compaction summaries) and turns without a timestamp
    ///   (`startMs == 0`, which `ChatView` never draws a prompt row for).
    /// - When `honoursOrigin` is true, excludes prompts marked `origin == .other` (gitmoot,
    ///   scripts, other agents) so the list reflects human prompts sent to this agent.
    public static func extract(
        from turns: [TranscriptTurn],
        honoursOrigin: Bool = false
    ) -> [AgentPromptHistoryItem] {
        var result: [AgentPromptHistoryItem] = []
        result.reserveCapacity(turns.count)
        for turn in turns.reversed() {
            guard turn.startMs > 0, let author = turn.promptAuthor else { continue }
            if honoursOrigin, turn.promptOrigin == .other { continue }
            guard let excerpt = promptExcerpt(for: turn) else { continue }
            result.append(AgentPromptHistoryItem(
                turnID: turn.id,
                excerpt: excerpt,
                startMs: turn.startMs,
                author: author,
                origin: turn.promptOrigin,
                replyPreview: replyExcerpt(for: turn)
            ))
        }
        return result
    }

    /// Compact relative age string (`"now"`, `"5m"`, `"2h"`, `"3d"`), or `""` when `unixMs == 0`.
    public static func shortAge(fromUnixMs unixMs: UInt64, nowMs: UInt64) -> String {
        guard unixMs > 0 else { return "" }
        let elapsedSeconds = nowMs > unixMs ? Int((nowMs - unixMs) / 1_000) : 0
        if elapsedSeconds < 60 { return "now" }
        let minutes = elapsedSeconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }

    public static func promptExcerpt(for turn: TranscriptTurn) -> String? {
        if let parsed = turn.attachmentPrompt {
            let caption = compactSingleLine(parsed.caption, maxLength: maxExcerptLength)
            if !caption.isEmpty { return caption }
            if parsed.files.count == 1, let file = parsed.files.first {
                let name = compactSingleLine(file.name, maxLength: maxExcerptLength)
                if !name.isEmpty { return name }
                return file.isImage ? "Photo" : "Attachment"
            }
            if parsed.files.count > 1 {
                return "\(parsed.files.count) attachments"
            }
        }
        guard let raw = turn.promptText else { return nil }
        let cleaned = compactSingleLine(raw, maxLength: maxExcerptLength)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func replyExcerpt(for turn: TranscriptTurn) -> String? {
        for item in turn.items.reversed() {
            if case .reply(_, let text, _) = item {
                let cleaned = compactSingleLine(text, maxLength: maxReplyPreviewLength)
                if !cleaned.isEmpty { return cleaned }
            }
        }
        return nil
    }

    private static func compactSingleLine(_ text: String, maxLength: Int) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }
}

/// Pure jump planner for navigating to a prompt in `ChatView` (via upper/lower prompt arrows
/// or tapping an entry in the per-agent prompt history).
///
/// Solves two root causes of slow/buggy prompt jumping:
/// 1. When the target row lies above `currentDrawnStart`, widens `drawWindow` directly in **one**
///    step to include the target plus `topContextPadding` rows above it (so `topSentinel` does
///    not sit directly against the top edge and fire a competing `showOlder` / `restoreOlderWindow`).
/// 2. Disables sluggish animated `withAnimation { proxy.scrollTo(...) }` glides whenever the jump
///    widens the window, crosses more than `animatedJumpRowThreshold` rows, or Reduce Motion is on,
///    so far jumps land immediately instead of dragging across dozens of rows or stopping short.
public struct ChatPromptJumpPlan: Equatable, Sendable {
    /// Extra rows included above the target when widening the render window in one step,
    /// keeping `topSentinel` clear of the viewport top when earlier rows exist.
    public static let topContextPadding: Int = 2
    /// Maximum row distance for an animated in-window glide; farther jumps snap immediately.
    public static let animatedJumpRowThreshold: Int = 12
    /// Wait before verifying jump arrival: 2 frames for instant jumps, 320 ms for short glides.
    public static let instantSettleDelayMs: UInt64 = 32
    public static let animatedSettleDelayMs: UInt64 = 320

    public let targetRowIndex: Int
    public let targetRowID: String
    public let needsWindowWidening: Bool
    public let windowStartIndex: Int
    public let shouldAnimate: Bool

    public var settleInitialDelayMs: UInt64 {
        shouldAnimate ? Self.animatedSettleDelayMs : Self.instantSettleDelayMs
    }

    public init(
        targetRowIndex: Int,
        targetRowID: String,
        needsWindowWidening: Bool,
        windowStartIndex: Int,
        shouldAnimate: Bool
    ) {
        self.targetRowIndex = targetRowIndex
        self.targetRowID = targetRowID
        self.needsWindowWidening = needsWindowWidening
        self.windowStartIndex = windowStartIndex
        self.shouldAnimate = shouldAnimate
    }

    /// Computes the jump plan for `targetRowIndex`, or `nil` when out of bounds.
    public static func plan(
        targetRowIndex: Int,
        targetRowID: String,
        currentDrawnStart: Int,
        currentAnchorIndex: Int?,
        totalRows: Int,
        reduceMotion: Bool
    ) -> ChatPromptJumpPlan? {
        guard totalRows > 0, targetRowIndex >= 0, targetRowIndex < totalRows else { return nil }
        let clampedDrawnStart = min(max(currentDrawnStart, 0), totalRows - 1)
        let needsWindowWidening = targetRowIndex < clampedDrawnStart
        let windowStartIndex = needsWindowWidening
            ? max(0, targetRowIndex - Self.topContextPadding)
            : clampedDrawnStart
        let isShortInWindowJump: Bool
        if let anchor = currentAnchorIndex, !needsWindowWidening {
            isShortInWindowJump = abs(targetRowIndex - anchor) <= Self.animatedJumpRowThreshold
        } else {
            isShortInWindowJump = false
        }
        let shouldAnimate = !reduceMotion && isShortInWindowJump
        return ChatPromptJumpPlan(
            targetRowIndex: targetRowIndex,
            targetRowID: targetRowID,
            needsWindowWidening: needsWindowWidening,
            windowStartIndex: windowStartIndex,
            shouldAnimate: shouldAnimate
        )
    }
}

/// Pure coordination state for prompt navigation in `ChatView`.
///
/// Owns a **single monotonic navigation generation** shared across `Up` (including async
/// older-page fetches), `Down`, history picker jumps, `Jump to latest`, Find, reader scroll
/// input, and pane transitions. Any newer navigation supersedes an in-flight older-page fetch
/// or settling jump so a late-arriving older page can still merge into `turns` without ever
/// scrolling and overriding the newer navigation.
///
/// While a jump is widening the render window, scrolling, and settling, this coordinator also
/// suppresses competing scroll-to-bottom mechanics (`followingLatest` re-engagement on deceleration
/// end, display-link tail-follow `jumpToLatest`, `slideWindowToTail`) and competing top-sentinel
/// `showOlder` reveals so nothing fights or snaps back the jump.
///
/// Reader input fails safe through ONE path, `readerInput()`: every sample retires the active
/// jump or search, the scroll anchor of any older-page fetch in flight (`beginOlderFetch`), and
/// turns a top-sentinel check the jump deferred into a recheck that runs only once the reader's
/// takeover settles (`readerTakeoverSettled`). Nothing reader input retires can scroll the chat
/// back to where the reader left: a page that lands afterwards still merges, and is drawn from
/// the current top only when the top sentinel is on screen then (`olderPageLanded`).
public struct ChatPromptJumpCoordinator: Equatable, Sendable {
    /// Active prompt-navigation operation owned by the current `generation`.
    public enum Operation: Equatable, Sendable {
        case idle
        case searching
        case jumping(turnID: String, landedAtBottom: Bool, deferredOlderCheck: Bool)
    }

    /// Decisions produced when an active jump settles for its matching `generation`.
    public struct JumpCompletion: Equatable, Sendable {
        /// Re-enable live tail-follow because this jump landed or settled at the bottom-clamped
        /// offset with no blockers.
        public let restoreTailFollow: Bool
        /// Re-check ordinary top-sentinel upward paging once because the top sentinel became
        /// visible while this jump suppressed `showOlder` and is still visible on settle.
        public let shouldCheckOlder: Bool

        public init(restoreTailFollow: Bool, shouldCheckOlder: Bool) {
            self.restoreTailFollow = restoreTailFollow
            self.shouldCheckOlder = shouldCheckOlder
        }
    }

    /// An older-page fetch that wants to keep the row on top in place when its page lands.
    public struct OlderFetchTicket: Equatable, Sendable {
        public let generation: Int
        let fetch: Int
    }

    /// What a finished older-page fetch brought.
    public enum OlderPage: Equatable, Sendable {
        /// No page, or one whose entries were all known.
        case nothing
        /// New entries that added no row: more steps of the group already on top.
        case entriesOnly
        /// New entries that changed the rows.
        case rows
    }

    /// What a finished older-page fetch may do to the scroll position.
    public enum OlderPageLanding: Equatable, Sendable {
        /// Nothing moved the chat since the fetch started: draw the page and keep the row that
        /// was on top where it was.
        case restoreAnchor
        /// The fetch's anchor was retired, but the top sentinel is on screen now: draw the
        /// loaded rows above the CURRENT top row.
        case revealFromCurrentTop
        /// The page drew no row and the top sentinel is still on screen: fetch the next one.
        case fetchNext
        /// Leave the scroll position alone. The page (if any) stays merged and undrawn until
        /// the reader reaches the top again.
        case mergeOnly
    }

    public private(set) var generation: Int = 0
    public private(set) var operation: Operation = .idle
    /// A jump the reader took over had deferred a top-sentinel check: recheck the sentinel once
    /// the takeover settles (`readerTakeoverSettled`), never while the reader is still moving.
    public private(set) var olderCheckAfterTakeover = false
    private var fetchSequence = 0
    /// The older-page fetch whose anchor may still be restored; nil once reader input or any
    /// navigation retired it.
    private var olderFetchOwner: Int?
    /// The generation of an anchor restore a landed page queued (`.restoreAnchor`) and that has
    /// not scrolled yet (`anchorRestoreSettled`). Its scroll runs only while the generation is
    /// unchanged, so reader input advances the generation to retire it.
    private var queuedAnchorRestore: Int?
    /// Find closed and nothing has moved the chat since: the first scroll sample at the bottom
    /// follows the tail again (`resumesTailFollowAfterFind`).
    private var tailFollowAwaitsBottom = false

    public init() {}

    /// True while an older-page fetch started by `beginOlderFetch` may still restore its anchor.
    public var hasOlderFetchAnchor: Bool { olderFetchOwner != nil }

    /// True while a landed page's anchor restore is queued and still owns the scroll position.
    public var hasQueuedAnchorRestore: Bool { queuedAnchorRestore == generation }

    /// The single retirement path for reader input (a drag, a deceleration, a wheel or trackpad
    /// scroll, or a settle sample that saw the chat move): retires the active jump or `Up`
    /// search, any older-page fetch anchor, any anchor restore a landed page queued, and any
    /// restore queued for a settled jump the chat still holds (`hadSettledJump`), and keeps a
    /// top-sentinel check the jump had deferred for when the takeover settles. Safe to call on
    /// every input sample: with nothing to retire it leaves the generation alone, so the
    /// reader's own reveals at the top keep their anchor.
    public mutating func readerInput(hadSettledJump: Bool) {
        tailFollowAwaitsBottom = false
        olderFetchOwner = nil
        let restoreQueued = hasQueuedAnchorRestore
        queuedAnchorRestore = nil
        switch operation {
        case .idle:
            guard restoreQueued || hadSettledJump else { return }
        case .searching:
            break
        case .jumping(_, _, let deferredOlderCheck):
            if deferredOlderCheck { olderCheckAfterTakeover = true }
        }
        generation += 1
        operation = .idle
    }

    /// The reader's takeover settled (the drag and its deceleration ended, or a wheel gesture
    /// ended). Returns whether the top sentinel should be paged once now, judged by the
    /// sentinel's geometry at this moment, and consumes the pending recheck either way.
    public mutating func readerTakeoverSettled(
        topSentinelVisible: Bool,
        finding: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        defer { olderCheckAfterTakeover = false }
        return olderCheckAfterTakeover
            && operation == .idle
            && topSentinelVisible
            && !finding
            && !hasPendingJump
    }

    /// Starts an older-page fetch that keeps the current top row in place when it lands,
    /// superseding any earlier fetch's anchor.
    public mutating func beginOlderFetch() -> OlderFetchTicket {
        fetchSequence += 1
        olderFetchOwner = fetchSequence
        return OlderFetchTicket(generation: generation, fetch: fetchSequence)
    }

    /// The fetch for `ticket` finished and brought `page`. `topSentinelVisible`: the sentinel's
    /// geometry now, not when the fetch started.
    public mutating func olderPageLanded(
        _ ticket: OlderFetchTicket,
        page: OlderPage,
        topSentinelVisible: Bool
    ) -> OlderPageLanding {
        let owned = ticket.generation == generation && olderFetchOwner == ticket.fetch
        if olderFetchOwner == ticket.fetch { olderFetchOwner = nil }
        switch page {
        case .nothing: return .mergeOnly
        case .entriesOnly: return topSentinelVisible ? .fetchNext : .mergeOnly
        case .rows: break
        }
        if owned {
            queuedAnchorRestore = generation
            return .restoreAnchor
        }
        return topSentinelVisible ? .revealFromCurrentTop : .mergeOnly
    }

    /// The anchor restore queued for `generation` has scrolled (or was superseded): reader
    /// input no longer needs to retire it.
    public mutating func anchorRestoreSettled(generation: Int) {
        if queuedAnchorRestore == generation { queuedAnchorRestore = nil }
    }

    public var activeTurnID: String? {
        if case .jumping(let turnID, _, _) = operation { return turnID }
        return nil
    }

    public var isJumping: Bool {
        if case .jumping = operation { return true }
        return false
    }

    /// True while an `Up` older-page search is actively waiting for older history.
    public var isSearchingPrevious: Bool {
        operation == .searching
    }

    /// True when the active jump has observed landing at the bottom-clamped offset.
    public var landedAtBottom: Bool {
        if case .jumping(_, let atBottom, _) = operation { return atBottom }
        return false
    }

    /// True when a top-sentinel upward-paging check was deferred while the active jump owned
    /// the viewport.
    public var hasDeferredOlderCheck: Bool {
        if case .jumping(_, _, let deferred) = operation { return deferred }
        return false
    }

    /// True while a jump is widening, scrolling, or settling: suppresses tail-follow snapback.
    public var suppressesTailFollow: Bool { isJumping }

    /// True while a jump or `Up` older-page search is active: suppresses top-sentinel `showOlder`.
    public var suppressesTopSentinelPaging: Bool { isJumping || isSearchingPrevious }

    /// Starts an async `Up` older-page search, superseding any prior jump/search, and returns
    /// its navigation generation token.
    @discardableResult
    public mutating func beginPreviousSearch() -> Int {
        tailFollowAwaitsBottom = false
        generation += 1
        operation = .searching
        olderCheckAfterTakeover = false
        return generation
    }

    /// True when `generation` is still the active `Up` older-page search.
    public func isCurrentSearch(generation: Int) -> Bool {
        self.generation == generation && operation == .searching
    }

    /// Ends the `Up` older-page search for `generation` (no-op if already superseded/cancelled).
    public mutating func endPreviousSearch(generation: Int) {
        guard self.generation == generation, operation == .searching else { return }
        operation = .idle
    }

    /// Starts a new jump to `turnID`, superseding any prior jump or pending `Up` older-page
    /// search, and returns its navigation generation token.
    @discardableResult
    public mutating func beginJump(to turnID: String) -> Int {
        tailFollowAwaitsBottom = false
        generation += 1
        operation = .jumping(turnID: turnID, landedAtBottom: false, deferredOlderCheck: false)
        olderCheckAfterTakeover = false
        return generation
    }

    /// True when `turnID` and `generation` match the currently tracked jump.
    public func isCurrent(turnID: String, generation: Int) -> Bool {
        guard self.generation == generation,
              case .jumping(let active, _, _) = operation else { return false }
        return active == turnID
    }

    /// Records that the jump for `generation` landed at the bottom-clamped offset (e.g. jumping
    /// to the latest prompt whose short response fits on screen). Preserved through settle even
    /// if live output extends the transcript before settle completes, until cancelled by reader
    /// input, Find, or a newer navigation.
    public mutating func noteJumpLandedAtBottom(generation: Int) {
        guard self.generation == generation,
              case .jumping(let turnID, _, let deferredOlderCheck) = operation else { return }
        operation = .jumping(turnID: turnID, landedAtBottom: true, deferredOlderCheck: deferredOlderCheck)
    }

    /// Records that the top sentinel was visible while an active jump suppressed `showOlder`,
    /// so settling that same generation re-checks upward paging once suppression lifts.
    public mutating func noteTopSentinelSuppressed() {
        guard case .jumping(let turnID, let landedAtBottom, _) = operation else { return }
        operation = .jumping(turnID: turnID, landedAtBottom: landedAtBottom, deferredOlderCheck: true)
    }

    /// Marks the jump for `generation` finished settling (no-op if superseded or cancelled),
    /// returning whether live tail-follow should be re-enabled and whether a deferred
    /// top-sentinel upward-paging check should now run.
    @discardableResult
    public mutating func finishJump(
        generation: Int,
        settledAtBottom: Bool = false,
        topSentinelVisible: Bool = false,
        finding: Bool = false,
        userInteracting: Bool = false,
        hasPendingJump: Bool = false
    ) -> JumpCompletion {
        guard self.generation == generation,
              case .jumping(_, let landedAtBottom, let deferredOlderCheck) = operation else {
            return JumpCompletion(restoreTailFollow: false, shouldCheckOlder: false)
        }
        operation = .idle
        let restoreTailFollow = (landedAtBottom || settledAtBottom)
            && !finding
            && !userInteracting
            && !hasPendingJump
        let shouldCheckOlder = deferredOlderCheck
            && topSentinelVisible
            && !finding
            && !hasPendingJump
        return JumpCompletion(restoreTailFollow: restoreTailFollow, shouldCheckOlder: shouldCheckOlder)
    }

    /// Cancels any active jump or `Up` older-page search (on Find open, `Jump to latest`,
    /// form submit, or pane switch/disappear).
    public mutating func cancel() {
        tailFollowAwaitsBottom = false
        generation += 1
        operation = .idle
        olderCheckAfterTakeover = false
        olderFetchOwner = nil
    }

    /// Whether the display-link observer may auto-scroll to the tail (`jumpToLatest`/`glideToLatest`).
    public func allowsAutoTailFollow(
        loaded: Bool,
        followingLatest: Bool,
        finding: Bool,
        userInteracting: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard !suppressesTailFollow, !hasPendingJump else { return false }
        return loaded && followingLatest && !finding && !userInteracting
    }

    /// Find closed. Its bar and the keyboard still leave and resize the chat, so the follow is
    /// decided by the scroll samples from here on, until reader input or a navigation takes over.
    /// A jump that closed Find decides the follow itself (`finishJump`).
    public mutating func findClosed() {
        tailFollowAwaitsBottom = !isJumping
    }

    /// Whether this scroll sample re-engages `followingLatest` after Find closed: true once, for
    /// the first sample at the bottom.
    public mutating func resumesTailFollowAfterFind(
        isAtBottom: Bool,
        finding: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard tailFollowAwaitsBottom,
              allowsDecelerationTailReengage(isAtBottom: isAtBottom, finding: finding,
                                             hasPendingJump: hasPendingJump) else { return false }
        tailFollowAwaitsBottom = false
        return true
    }

    /// Whether deceleration ending, or Find closing, may re-engage `followingLatest` when
    /// `isAtBottom` is true.
    public func allowsDecelerationTailReengage(
        isAtBottom: Bool,
        finding: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard !suppressesTailFollow, !hasPendingJump else { return false }
        return isAtBottom && !finding
    }

    /// Whether `slideWindowToTail()` may trim rows above the tail window.
    public func allowsWindowSlideToTail(
        landed: Bool,
        followingLatest: Bool,
        finding: Bool,
        sendIsLanding: Bool,
        hasPendingJump: Bool
    ) -> Bool {
        guard !suppressesTailFollow, !hasPendingJump else { return false }
        return landed && followingLatest && !finding && !sendIsLanding
    }
}

/// Display state for the per-agent prompt history popover/sheet (`AgentPromptHistorySheet`).
///
/// Reserves the empty state strictly for a completed live initial load with 0 prompts so
/// Terminal-first users on a cold open (or after a failed initial load / empty disk cache)
/// never see a false "No prompts yet" state.
public enum AgentPromptHistorySheetState: Equatable, Sendable {
    /// Initial live transcript load has not completed yet (cold open or retry in flight).
    case loading
    /// Initial live load failed (or transcript is unavailable) with no prompts to display.
    case failed(message: String)
    /// Initial live load completed cleanly and returned 0 prompts.
    case empty(hasOlder: Bool)
    /// At least one prompt is available to show. When Chat is unavailable (e.g. cached prompts
    /// shown during a recoverable `transcript_unsupported` refusal), `canJump` is false so rows
    /// stay readable without dismissing to Terminal, and `showsRetry` surfaces an inline Retry.
    case prompts(canJump: Bool, unavailableMessage: String?, showsRetry: Bool)

    public static let defaultUnavailableMessage = "Transcript isn't available right now."

    /// Whether tapping a prompt row can dismiss the sheet and jump to that prompt in Chat.
    public var canJump: Bool {
        if case .prompts(let canJump, _, _) = self { return canJump }
        return false
    }

    /// Whether the sheet exposes a Retry action (full-sheet error or inline unavailable banner).
    public var showsRetry: Bool {
        switch self {
        case .failed:
            return true
        case .prompts(_, _, let showsRetry):
            return showsRetry
        case .loading, .empty:
            return false
        }
    }

    /// `availability` is the pane's one Chat availability input: rows are selectable only when
    /// it permits selection, with no default that could silently make them selectable.
    public static func resolve(
        promptCount: Int,
        hasLoadedInitial: Bool,
        isLoadingInitial: Bool,
        initialFailure: String?,
        availability: AgentPromptHistoryAvailability,
        hasOlder: Bool
    ) -> AgentPromptHistorySheetState {
        let trimmedFailure: String? = {
            guard let initialFailure else { return nil }
            let trimmed = initialFailure.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        if promptCount > 0 {
            if availability.permitsSelection {
                return .prompts(canJump: true, unavailableMessage: nil, showsRetry: false)
            }
            let message = trimmedFailure ?? defaultUnavailableMessage
            let showsRetry = availability == .recovering || trimmedFailure != nil
            return .prompts(canJump: false, unavailableMessage: message, showsRetry: showsRetry)
        }
        if isLoadingInitial {
            return .loading
        }
        if let trimmedFailure {
            return .failed(message: trimmedFailure)
        }
        if !availability.permitsSelection {
            return .failed(message: defaultUnavailableMessage)
        }
        if !hasLoadedInitial {
            return .loading
        }
        return .empty(hasOlder: hasOlder)
    }
}

/// Whether the pane's Chat can take a prompt-history selection: the ONE availability input the
/// history toolbar button, its popover/sheet, and the pane's selection handler share. There is
/// no default; the pane resolves it once from its Chat support and refusal state.
public enum AgentPromptHistoryAvailability: Equatable, Sendable {
    /// Chat is available: rows are selectable and jump to their prompt in Chat.
    case chat
    /// Chat is temporarily refused (recoverable `transcript_unsupported`): cached rows stay
    /// readable, not selectable, with an inline Retry.
    case recovering
    /// Chat is not available and not recovering: rows are readable only.
    case unavailable

    /// `chatAvailable`: the agent supports Chat and the transcript is not refused.
    /// `recoveryNeeded`: the refusal is recoverable.
    public static func resolve(chatAvailable: Bool, recoveryNeeded: Bool) -> Self {
        if chatAvailable { return .chat }
        return recoveryNeeded ? .recovering : .unavailable
    }

    /// Whether a prompt row may be selected to jump to it in Chat.
    public var permitsSelection: Bool { self == .chat }

    /// Whether the pane header keeps the prompt history button (and its popover/sheet
    /// presenter) mounted: always while it is presented, so a refusal never tears down an open
    /// sheet, and otherwise outside a topic chat while Chat is available or recovering.
    public func keepsPresenter(showingTopicChat: Bool, isPresented: Bool) -> Bool {
        isPresented || (!showingTopicChat && self != .unavailable)
    }

    /// Whether the owner's More menu offers a fallback entry to open per-agent prompt history
    /// (when the right toolbar's Prompts tab is not reachable in the current view).
    public func offersMenuFallback(rightToolbarReachable: Bool, showingTopicChat: Bool) -> Bool {
        !rightToolbarReachable && !showingTopicChat && self != .unavailable
    }
}

/// Footer state for the "Load earlier prompts" control inside `AgentPromptHistorySheet`.
public enum AgentPromptHistoryOlderState: Equatable, Sendable {
    /// No earlier pages remain on the server.
    case hidden
    /// Ready to fetch the next older page.
    case ready
    /// Older-page fetch is currently in flight.
    case loading
    /// Older-page fetch failed or timed out; show error + Retry inside the sheet.
    case failed(message: String)

    public static let defaultFailureMessage = "Couldn't load earlier prompts."

    public static func resolve(
        hasOlder: Bool,
        loadingOlder: Bool,
        olderFailed: Bool,
        failureMessage: String? = nil
    ) -> AgentPromptHistoryOlderState {
        guard hasOlder else { return .hidden }
        if loadingOlder { return .loading }
        if olderFailed {
            let trimmed = failureMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failed(message: trimmed.isEmpty ? defaultFailureMessage : trimmed)
        }
        return .ready
    }
}
