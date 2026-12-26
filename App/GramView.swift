import HerdrKit
import os
import SwiftUI
import UIKit

/// The unread-gram count, lifted out of `GramView` so the tab bar can badge it
/// even while the Gram tab is off-screen. Owned by the session-scoped home view;
/// GramView writes it on load / mark-read while visible, and an ambient poller
/// keeps it fresh while another tab is showing.
final class GramUnreadTracker: ObservableObject {
    @Published var count = 0
}

/// The Gram page: the owner's side of the owner<->agent message channel.
///
/// The app is the OWNER. This shows the inbox (agent->owner messages the fleet
/// sent, plus the owner's own posts and their claim state) newest-first, and a
/// composer to post to the shared grab-queue or, with an "@name", one agent directly.
/// Up to `ComposerStaging.maxAttachments` files can be staged, and each sends as its own
/// message. A received file draws as a card (`GramFileCard`, `GramImageCard`) that
/// downloads and previews it; long-pressing a message opens its menu, whose Delete
/// removes it — and its file bytes — for good, which is what makes gram safe for a
/// short-lived secret like a temporary API key.
///
/// Nav-agnostic: it renders its own content, has no close control of its own (it is a
/// persistent tab), owns its polling and never blocks the caller.
struct GramView: View {
    let client: HerdrClient
    /// Shared unread count for the tab-bar badge. Optional (defaulted) so existing
    /// call sites (and the DEBUG harness) compile unchanged; written on load and
    /// mark-read so reading a message clears the badge without leaving the tab.
    var unread: GramUnreadTracker? = nil
    /// Which "conversation" is shown — Inbox (false) or Saved (true). OWNED BY THE HOST, not
    /// by this view, because on regular width the selector lives in the app's real
    /// NavigationSplitView sidebar rather than inside this page. A sibling column cannot drive
    /// a `@State` in here, so the state is hoisted and both layouts read the same binding.
    @Binding var showingSaved: Bool
    /// Bumped by the host to request a reload. The regular-width refresh affordance moved to
    /// the sidebar with the rest of the selector, and a sidebar button cannot call this view's
    /// async `load` directly — so it changes a token and `onChange` performs the load, the same
    /// one-shot-signal pattern the terminal uses for jump-to-tail and collapse.
    var refreshToken: Int = 0
    /// Bumped by the host's sidebar Read-all button, same one-shot-signal reason as
    /// `refreshToken`: a sibling column cannot call this view's async `markAllRead` directly.
    /// Defaulted so the phone call site (which has its own header button) omits it.
    var readAllToken: Int = 0
    /// The host's search text (the iPad/Mac sidebar field). When set, the feed filters by it
    /// and the page draws no search control of its own. Declared after `readAllToken` so the
    /// memberwise init keeps its order (see the sidebar call site).
    var searchText: Binding<String>? = nil
    /// Bumped by the host when the owner taps Gram while it is already selected (the iPhone
    /// tab bar, the iPad section bar): the shown feed, the inbox or Saved, goes to its newest
    /// message at the bottom, not the system's scroll-to-top (see `WindowedBottomFeed`).
    var newestToken: Int = 0
    /// The board's agents (live, local and federated), so the "@" list and the sheet offer
    /// every agent Gram can write to, not only those that wrote in the loaded messages.
    var roster: [AgentInfo] = []
    /// Prompt history store and opener for the compact Gram top bar.
    var promptLog: PromptLogStore? = nil
    var promptLogOpener: PromptLogOpener? = nil
    /// Whether Gram is the active tab on screen. Tab-bar hosts pass `selectedTab == .gram`
    /// so leaving Gram unmounts the eager feed instead of keeping it in the hierarchy for
    /// background snapshots; standalone hosts keep the default `true`.
    var isTabActive: Bool = true

    /// The last server snapshot (newest first) and the owner's just-posted messages
    /// not yet reflected in a snapshot. `messages` composes them so a background poll
    /// can never drop an optimistic post it hasn't caught up to.
    /// The server snapshot, held in a store that OUTLIVES this view: on iPad the page
    /// is destroyed whenever the section changes, and a view-local list meant every
    /// return re-fetched the whole store behind a spinner. Accessed through
    /// `serverMessages` below so the rest of the page reads unchanged.
    @ObservedObject private var inboxStore = GramInboxStore.shared
    /// The last server snapshot, newest first. Read-only: every mutation goes through
    /// a `GramInbox` method so the digest is invalidated with the change (a locally
    /// altered list must not be re-validated by a digest the daemon issued for the
    /// list before it).
    private var serverMessages: [GramMessage] { inboxStore.inbox.messages }
    @State private var pendingPosts: [GramMessage] = []
    @State private var phase: LoadPhase = .loading
    @State private var draft: String = ""
    /// The agent the reader picked from the @ list or the agents sheet, by its exact sender
    /// ID: it addresses the draft while the draft's addressing mention still names it, so a
    /// name two agents share (a local and a relayed clientloop) goes to the one picked.
    /// Dropped when that mention is edited away.
    @State private var pickedAgent: GramRecipient?
    /// The field's caret as a UTF-16 distance from the end of the draft. The field keeps that
    /// distance when the draft is replaced from here (an @ completion), so it stays right
    /// without a report from the field. 0 = the end.
    @State private var draftCaretFromEnd = 0
    /// UIKit owns the multiline field; focus is mirrored through its delegate.
    @State private var composerFocused = false
    @StateObject private var composerKeyboard = ComposerKeyboard()
    /// True while dictating into the composer, so the field is disabled (typing can't be
    /// overwritten by the next partial) while the live transcript still appends.
    @State private var draftDictating = false
    /// Any presentation inside Gram (Prompt History, attach picker) covering the composer.
    @State private var gramCovered = false
    private var isComposerCovered: Bool {
        gramCovered || showingAgentsSheet || showAttachSheet || preview != nil || exportFile != nil
    }
    /// The Gram page's height (feed, banner and composer together, above the keyboard). The
    /// composer cannot change it: its growth only moves space between the feed and itself.
    @State private var pageHeight: CGFloat = 0
    /// The error/notice banner's height above the composer (0 without one).
    @State private var bannerHeight: CGFloat = 0
    /// Kept out of the editor's room on top of the 48 pt it already leaves: the card grows by
    /// a few points more than the editor's text height (its handle row and paddings), so the
    /// visible feed below the header must not be budgeted to the point.
    private static let feedRoomCushion: CGFloat = 12
    /// The composer card's height, for `composerAtRest` only.
    @State private var composerCardHeight: CGFloat = 0
    /// The composer's recipient hint line above the card (0 without one).
    @State private var composerHintHeight: CGFloat = 0
    /// The composer's active reply banner above the card (0 when not replying).
    @State private var replyBannerHeight: CGFloat = 0
    /// Whether the connected daemon advertises `capabilities.gram_reply` (herdr#808).
    /// Gates Reply UI entry points and `reply_to` wire parameters so older daemons are unaffected.
    @State private var supportsGramReply = false
    /// The message the owner is currently replying to, shown in a compact banner above the composer.
    @State private var replyingTo: GramMessage?
    /// Briefly highlighted message id after tapping a quoted reply preview.
    @State private var highlightedReplyID: String?
    /// Identity token so an older highlight clear timer never clears a newer jump's highlight.
    @State private var highlightReplyToken = 0
    /// Unified navigation-intent state for jumping from a quoted reply preview (coordinating
    /// search clearing, `renderLimit` widening, and one-shot consumption so returning from
    /// Saved never replays an old jump).
    @State private var replyJump = GramReplyJumpState()
    /// True while a quote-jump scroll task is in flight so `trimWindowIfAtBottom` cannot
    /// shrink a widened window before the scroll lands.
    @State private var replyJumpInFlight = false
    /// Bounded older-page fetch when jumping to a quoted parent that isn't loaded yet.
    @State private var jumpFetchTask: Task<Void, Never>?
    /// Generation-guarded route state preserving an explicit `@recipient` across a
    /// partially-failed multi-attachment send after the captioned file cleared `draft`.
    @State private var attachmentRoute = GramAttachmentRouteState()
    /// Wake signal interrupting `pollLoop`'s long sleep when a newly posted message enters
    /// `notification.status == .pending`.
    @State private var pollWake = PollWake()
    /// Single UIKit pan controller for rightward swipe-to-reply on owner inbox rows.
    @State private var replySwipeController = GramReplySwipeController()
    /// The composer's padding around its card (top 4 + bottom 8).
    private static let composerPadding: CGFloat = 12
    /// The room the composer's pull-to-expand editor may grow into (`composerEditorRoom`):
    /// the page below the floating header, less the banner, the resting composer (hint,
    /// reply banner, padding, one-row card) and the cushion. From measurements the editor cannot move, on
    /// purpose: it used to be the feed's measured height plus the card's growth, two values
    /// updated in different passes, and while the editor opened they disagreed frame after
    /// frame; SwiftUI never settled (main thread busy, the composer UI test hung on CI's iPhone).
    private var composerRoom: CGFloat {
        max(0, pageHeight - headerBottom - bannerHeight - composerHintHeight - replyBannerHeight - Self.composerPadding
            - ComposerStyle.restingHeight - Self.feedRoomCushion)
    }
    /// The composer is one row (not wrapped, no editor open): only then does a shrinking feed
    /// follow the reader to the bottom.
    private var composerAtRest: Bool { composerCardHeight <= ComposerStyle.restingHeight + 1 }
    @State private var sending = false
    /// A send failure. Kept SEPARATE from load state so a successful background poll
    /// never clears it before the owner sees it.
    @State private var sendError: String?
    /// A non-fatal refresh failure while messages are already shown.
    @State private var refreshNote: String?
    /// The list on screen is the first page `AppContentCache` kept from the last launch,
    /// and no load has answered yet: the "Updating" mark shows.
    @State private var showingCached = false
    /// Consecutive failed loads, reset by any success. Drives the poll backoff: a
    /// warm cache keeps `phase == .loaded` through a failure, so `phase` alone can no
    /// longer tell a healthy poll from a failing one.
    @State private var loadFailures = 0
    @State private var isLoading = false
    /// A manual refresh that arrived while a load was already running.
    ///
    /// `load` takes one at a time, and the ambient 6s poll means a tap often lands mid
    /// flight — so the tap was silently dropped and the button genuinely did nothing.
    /// The request is remembered and run once the in-flight load finishes.
    @State private var refreshQueued = false
    /// What the reader's manual refresh is doing or did (`ManualRefreshState`). One value, so
    /// the pill sheet's row and the banner show the same outcome, and a new request replaces
    /// the last one's result with progress at once. The poll never writes it: a spinner every
    /// six seconds on its own is noise, and a poll's failure stays in `refreshNote`. Its own
    /// slot, not `refreshNote`, because `load` clears that on every success, including each poll.
    @State private var manualRefreshState: ManualRefreshState = .idle
    /// Identity for a result's expiry, so a stale timer cannot clear a newer state.
    @State private var manualRefreshToken = 0
    /// A manual refresh is out (queued behind a load or running): the control shows it is working.
    private var manualRefreshing: Bool { manualRefreshState == .refreshing }
    /// A page fetch (older messages) in flight, kept apart from `isLoading` so the head
    /// poll and a scroll-driven page never block each other.
    @State private var isLoadingPage = false
    /// A failed page fetch, shown ON the sentinel so it survives the next successful
    /// head poll (which clears `refreshNote`) and gives the reader something to tap.
    @State private var pageError: String?
    /// A search's fetch of older pages for matches is running (`loadOlderMatches`): the
    /// sentinel and the "No matches in recent messages" button say so meanwhile.
    @State private var searchingOlder = false
    /// The last bounded search of older pages for the current query found nothing: how many
    /// messages are loaded now. The sentinel says so instead of falling silent. Cleared by a
    /// new query and by a search that finds a match.
    @State private var searchedOlderWithoutMatch: Int?
    /// Saved (bookmarked) Gram messages. Whether the Saved section is showing is the host's
    /// `showingSaved` binding above, not local state.
    @ObservedObject private var savedGrams = SavedGramStore.shared
    /// On regular width this page renders the feed + composer only; the Inbox/Saved selector and
    /// the refresh action live in the app's NavigationSplitView sidebar, so there is exactly ONE
    /// sidebar on screen. iPhone keeps its single column with the header toggle.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// Counts accepted sends so `ChatSendPress` plays on Gram's trailing composer slot.
    @State private var sendPresses = 0
    @State private var stableRows = GramStableRows()
    /// Tracks in-flight and recently-failed `gram.mark_read` calls so scrolling does not
    /// double-send while transient failures (e.g. waking from background while SSH reconnects)
    /// are retried automatically once their cooldown elapses, on foreground return, or on
    /// subsequent polls, bottom-reached, or landing sweeps.
    @State private var readTracker = GramReadTracker()
    /// Single cancellable retry task scheduled when visible unread rows fail `gram.mark_read`,
    /// so transient wake/reconnect errors clear automatically even if `pollLoop` is backed off.
    @State private var readRetryTask: Task<Void, Never>?
    /// Single cancellable post-layout sweep scheduled when live rows land or `feed.scrollTo`
    /// runs, catching newly laid-out visible rows once `onFeedPlacementChange` populates
    /// `feedVisibility.rows`.
    @State private var postLayoutReadSweepTask: Task<Void, Never>?
    /// True once a live server `load()` has landed during this visible visit, distinguishing
    /// a stale warm/cached open (0 unread) from subsequent live polls.
    @State private var hasLoadedLiveThisVisit = false
    /// Bumped when the first live `load()` of a warm/cached visit brings in unread messages
    /// after the feed already mounted on stale 0-unread data, re-running `WindowedBottomFeed`'s
    /// header-aware `openAt` settle loop so the feed lands on the first unread row instead of
    /// jumping past it to the bottom.
    @State private var reopenUnreadToken = 0
    /// Bumped when a new message arrives while the reader is pinned at the bottom, driving
    /// `WindowedBottomFeed`'s bounded bottom settle loop so bursts of tall caption+file rows
    /// stay scrolled to the bottom and mark visible arrivals read without a scroll event.
    @State private var followBottomToken = 0
    /// Suppresses `onChange(of: feedTip)`'s jump-to-bottom for the single live load that
    /// triggered `reopenUnreadToken`, so it does not fight the header-aware unread open scroll.
    @State private var suppressNextFeedTipScroll = false
    /// Free-text filter when the host does not supply shared search state.
    @State private var localSearch = ""
    /// Shared across sidebar and compact header when the host supplies `searchText`.
    private var search: String {
        get { searchText?.wrappedValue ?? localSearch }
        nonmutating set {
            if let searchText { searchText.wrappedValue = newValue } else { localSearch = newValue }
        }
    }
    private var searchBinding: Binding<String> { searchText ?? $localSearch }
    /// Whether the header's search field is showing (iPhone, or a host without a sidebar
    /// field): the magnifier-then-field the terminal header uses (`InlineSearchField`).
    @State private var searchOpen = false
    /// A query entered in the sidebar must remain visible and clearable after narrowing.
    private var searchFieldIsOpen: Bool { searchOpen || !search.isEmpty }
    @FocusState private var searchFocused: Bool
    /// The "N unread" rule: where it sits (the oldest unread message) and how many there
    /// were. Captured before the first mark-read of a visit, so reading the messages does not
    /// pull the rule away from under the reader. A visit ends when Gram goes off screen (the
    /// iPhone tab keeps this `@State` across tab switches), and a capture is also redone when
    /// unread goes from none to some, so a later unread message gets its own rule.
    @State private var unreadRule: UnreadRule?
    @State private var unreadRuleCaptured = false
    /// True once the feed has been scrolled to where it opens (the first unread message, else
    /// the newest) for this appearance. The
    /// first layout starts at the TOP, before the scroll runs, so until then rows appearing
    /// are not being read and the top sentinel is not a request for older messages.
    @State private var didInitialScroll = false
    /// Shows the "New messages" button: a message arrived while the reader was up in history.
    @State private var showingNewMessages = false
    /// The previously-top message after an older page landed above it; the feed scrolls back
    /// to it so the reader keeps their place.
    @State private var pageAnchorID: String?
    /// Which feed rows (and whether the bottom marker) are on screen. A reference box: it is
    /// read only from callbacks, so updating it on every scroll must not re-render the page.
    @State private var feedVisibility = FeedVisibility()
    /// Bumped each time the feed comes on screen. On iPhone Gram is a persistent tab: leaving
    /// it fires every tracker's `onDisappear` (clearing what is on screen), but coming back
    /// lays the feed out exactly as before, and `onGeometryChange` reports only CHANGES, so
    /// without this nothing would say the bottom or the rows are on screen again until the
    /// reader scrolled. See `onFeedPlacementChange` and the bottom/sentinel trackers.
    @State private var feedAppearance = 0
    /// Text segments opened with "Read more", by message id (segment indexes). Here rather
    /// than in the row so a row that is rebuilt (a new window, a search) does not fold it
    /// again; each row is handed only its own, so opening one re-renders only that row.
    @State private var expandedTexts: [String: Set<Int>] = [:]
    /// The "Gram ›" pill's sheet: Read all, the agents seen in Gram, and the shared queue.
    @State private var showingAgentsSheet = false
    /// The floating header's bottom edge in the page's coordinate space (`feedPageSpace`):
    /// the visible top of the feed, which scrolls on under the header.
    @State private var headerBottom: CGFloat = 0
    #if DEBUG
    /// The mock transport's recorded `gram.post` calls, for the `gram-post-calls` probe.
    @State private var postCallsProbe = ""
    /// "opened:<name>" once a file has been handed to a viewer, for the `gram-opened-file`
    /// probe.
    @State private var openedFileProbe = ""
    /// The mock's `gram.get_file` calls per id ("g2=0 g3=1 g11=0 g12=0"), for the `gram-get-file-calls`
    /// probe. Polled while a mock runs: prefetches start from rows, not from a page action.
    @State private var getFileProbe = ""
    /// How many older pages the paged mock has answered, for the `gram-list-pages` probe.
    @State private var listPagesProbe = 0
    #endif
    /// This device's machine label, for a local agent's "name · machine" line.
    @Environment(\.guestMachineLabel) private var localMachine
    /// True while a Read-all pass is running, so the button disables rather than stacking passes.
    @State private var markingAllRead = false
    /// A partial-failure report from a Read-all pass. Its OWN slot rather than `refreshNote`,
    /// which the 6-second poll clears on every success — same reasoning as `sendError`.
    @State private var markAllNote: String?

    /// Files the owner picked to attach to the next post (staged on disk at pick time),
    /// empty when none are staged. Several can be staged at once; each sends as its own
    /// gram message (the wire is one-file-per-message).
    @State private var attachedFiles: [ComposerAttachment] = []
    /// The paperclip's attach sheet (`composerAttachPicker`).
    @State private var showAttachSheet = false
    /// True while a photo-library batch is loading (iCloud items can take a moment).
    /// Gates Send and the paperclip so a text-only send can't race the load and a
    /// second pick can't start concurrently.
    @State private var loadingPhoto = false
    /// Uploads each staged file as it is added, so Send only posts; its per-file progress
    /// drives the chips. Released with the page, which abandons the draft.
    @State private var uploader = ComposerUploader()
    /// The file in flight, while a send runs.
    @State private var sendingAttachmentID: UUID?
    @State private var failedAttachmentID: UUID?
    /// Dismissed the "set up gram for your agents" card. It also auto-hides once any
    /// agent has messaged (proof they've set the skill up), so this is the manual out.
    @AppStorage("gram.setupCardDismissed") private var setupCardDismissed = false
    /// The UI text-size setting. Read in `body` only to observe it: `Typography.scale`
    /// is a global static outside SwiftUI's dependency graph, so a parent re-render
    /// does not re-run this separate child struct — without this, Gram would show
    /// old-size text after a size change until it re-rendered for another reason.
    @AppStorage("ui.fontScale") private var uiFontScale: Double = 1.0
    /// Momentary "Copied ✓" on the setup card's copy button.
    @State private var setupCommandCopied = false
    /// The opened file in its viewer (`gramFileViewer`): QuickLook, or the in-app viewer
    /// for a received web document.
    @State private var preview: GramPreview?
    /// The reader's open and save downloads, and the image prefetches, live OUTSIDE the
    /// page (#574), in the connection's store (`RootView` holds it): leaving Gram for
    /// Agents (a tab switch on iPhone, a section switch on iPad, which rebuilds this view)
    /// must not end them. See `GramDownloadStore`.
    @Environment(\.gramDownloads) private var downloads
    /// The page's WAIT on the reader's download (`followHeldDownload`), not the download:
    /// cancelled when the page goes off screen, so a late completion never presents a
    /// viewer or an export picker over another tab, and started again when it comes back.
    @State private var heldWait: Task<Void, Never>?
    /// The message id whose file the owner is opening or saving, to show its card's ring.
    /// One at a time; the image prefetch never takes this slot.
    private var downloadingFileFor: String? { downloads.held?.id }
    #if DEBUG
    /// Bumped at each touch-down under the HERDR_REDRAW_ON_TOUCH mock knob: a page pass, as
    /// a poll landing mid-tap would make (DebugTouchRedraw).
    @State private var debugTouchRedraws = 0
    #endif
    /// Bytes of the file received so far for the reader's download, against the file's
    /// expected size (`GramDownloadStore.Held.progress`). The owner's open/save streams
    /// chunks with `gram.get_file_chunk` (falling back to `gram.get_file` on older daemons),
    /// reporting file bytes directly.
    ///
    /// STAYS NIL UNTIL A CALLBACK ACTUALLY ARRIVES, so the card's ring spins while no
    /// progress has arrived yet rather than pinning a determinate ring at 0%.
    private var downloadBytes: (received: Int, total: Int)? { downloads.held?.progress }
    /// Bounds the image prefetches running at once (`GramImagePreview`).
    @State private var prefetchSlots = AsyncSlots(limit: GramImagePreview.maxConcurrentPrefetches)
    /// A Gram file downloaded and staged for export through the system document
    /// picker, so the owner saves it to a real, user-chosen location.
    @State private var exportFile: ExportFile?
    /// Ids the server has confirmed deleted, kept as tombstones so an in-flight poll
    /// (whose snapshot predates the delete) cannot resurrect the row for a few
    /// seconds. Cleared once the server's own snapshot also omits the id.
    @State private var deletedIDs: Set<String> = []

    // The pre-send size gate and the count cap both live on `ComposerStaging`
    // (nonisolated, so the photo importer and the terminal composer can read them):
    // `ComposerStaging.maxFileBytes` and `ComposerStaging.maxAttachments`.

    /// The list the page renders: optimistic posts first, then the server snapshot
    /// with those posts de-duped out once the server reflects them.
    private var messages: [GramMessage] {
        let pendingIDs = Set(pendingPosts.map(\.id))
        return (pendingPosts + serverMessages.filter { !pendingIDs.contains($0.id) })
            .filter { !deletedIDs.contains($0.id) }
    }

    /// Inbox rows after the search filter. Matches message text, the sender, the recipient,
    /// and an attachment's filename — a reader looking for "the key I sent keephair" searches
    /// by any of those, and matching only `text` would miss the last two.
    ///
    /// DELIBERATELY SEPARATE from `messages`: the unfiltered set is what `unreadCount`,
    /// `markReadIfNeeded` and `markAllRead` read, so an active search can never make the
    /// badge lie or hide a message from a Read-all pass. Do not fold the filter into
    /// `messages` itself.
    private var visibleMessages: [GramMessage] {
        Self.filterMessages(messages, search: search)
    }

    private static func filterMessages(_ list: [GramMessage], search: String) -> [GramMessage] {
        guard !search.isEmpty else { return list }
        return list.filter { message in
            message.text.localizedCaseInsensitiveContains(search)
                || message.from.localizedCaseInsensitiveContains(search)
                || message.senderName.localizedCaseInsensitiveContains(search)
                || (message.to ?? "").localizedCaseInsensitiveContains(search)
                || ((message.file ?? message.expiredFile)?.name ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    /// Saved rows after the same filter. `SavedGram` has no `to`, so sender + text + filename.
    private var visibleSaved: [SavedGram] {
        guard !search.isEmpty else { return savedGrams.saved }
        return savedGrams.saved.filter { saved in
            saved.text.localizedCaseInsensitiveContains(search)
                || saved.from.localizedCaseInsensitiveContains(search)
                || ((saved.file ?? saved.expiredFile)?.name ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    /// Where the "N unread" rule sits and the count it shows (see `unreadRule`).
    private struct UnreadRule: Equatable {
        let messageID: String
        let count: Int
    }

    /// The newest message in the whole loaded list (not the search-filtered one): what the
    /// feed follows in when it changes to a newer message.
    private struct FeedTip: Equatable {
        let id: String
        let createdUnixMs: UInt64
    }

    private var feedTip: FeedTip? {
        messages.max { $0.createdUnixMs < $1.createdUnixMs }
            .map { FeedTip(id: $0.id, createdUnixMs: $0.createdUnixMs) }
    }

    /// How many of the newest visible messages the feed draws (see `feedEntries`). Grows by
    /// a window each time the reader reaches the top; a new search starts it over.
    @State private var renderLimit = GramView.renderWindow
    /// 80 messages: two pages and change, a few screens of history, cheap to lay out.
    static var renderWindow: Int {
        #if DEBUG
        if let override = UITestConfig.environment["HERDR_GRAM_RENDER_WINDOW"].flatMap(Int.init),
           override > 0 { return override }
        #endif
        return 80
    }
    /// Loaded messages older than the drawn window: the top sentinel reveals them, no fetch.
    private var hasHiddenOlder: Bool { visibleMessages.count > renderLimit }
    /// The top sentinel searches older history for matches rather than loading the next page:
    /// a search is active. Search covers the loaded messages only (the daemon has no search),
    /// so reaching the top of the results is how the reader asks for older matches.
    private var sentinelSearchesOlder: Bool { !search.isEmpty }

    /// The newest `renderLimit` of the visible messages, oldest first, with their separators,
    /// unread rule and groups. Everything the feed draws comes from here.
    private var feedEntries: [GramFeedEntry] {
        GramFeedEntry.entries(oldestFirst: Array(visibleMessages.prefix(renderLimit).reversed()),
                              unreadRule: unreadRule.map { ($0.messageID, $0.count) })
    }

    private enum LoadPhase: Equatable {
        case loading
        case loaded
        /// The server does not offer gram yet (older daemon), or another load error.
        case unavailable(String)
    }

    var body: some View {
        // Observe the text-size setting so Gram re-renders at the new Typography.scale.
        let _ = uiFontScale
        #if DEBUG
        let _ = GramRowRenders.trace
        let _ = Self._printChanges()
        let _ = print("PROBE page draft \(draft.count) compared before \(GramRowRenders.takeCompared())")
        let _ = debugTouchRedraws
        #endif
        return feedBody
        .background(Palette.ground.ignoresSafeArea())
        .background { gramKeyboardShortcuts }
        #if DEBUG
        .overlay(alignment: .topLeading) { postCallsProbeView }
        // Mock knob HERDR_REDRAW_ON_TOUCH: a Gram pass at every touch-down (DebugTouchRedraw).
        .onAppear { DebugTouchRedraw.installIfEnabled() }
        .onReceive(NotificationCenter.default.publisher(for: DebugTouchRedraw.touchDown)) { _ in
            debugTouchRedraws &+= 1
        }
        #endif
        // Probe `capabilities.gram_reply` per connection and clear any stale reply state on switch.
        .task(id: ObjectIdentifier(client)) {
            replyingTo = nil
            attachmentRoute.invalidate()
            replyJump.clearPending()
            highlightedReplyID = nil
            supportsGramReply = false
            jumpFetchTask?.cancel()
            jumpFetchTask = nil
            await refreshCapabilities()
        }
        .onChange(of: inboxStore.inbox.storeID) { old, new in
            if old != new {
                replyingTo = nil
                attachmentRoute.invalidate()
                replyJump.clearPending()
                highlightedReplyID = nil
                jumpFetchTask?.cancel()
                jumpFetchTask = nil
            }
        }
        // Poll only while Gram is the active tab and mounted in the foreground (the host's
        // ambient poller tracks the badge while another tab is showing). Keying on both
        // cancels background sleeps (including 30 s failure backoffs) and refreshes at once
        // on tab return or foreground wake.
        .task(id: isTabActive && scenePhase.mountsChat) {
            guard isTabActive && scenePhase.mountsChat else { return }
            await pollLoop()
        }
        // A new visit's rule: unread went from none to some (a poll brought one in after
        // everything was read), so the old capture says nothing about it. Guarded on active
        // foreground visibility so a hidden tab never pre-captures a stale rule.
        .onChange(of: unreadCount) { old, new in
            if old == 0, new > 0, isTabActive, scenePhase.mountsChat { captureUnreadRule() }
        }
        // The sidebar's refresh button bumps `refreshToken`; consume the change here so a
        // sibling column can drive this view's async reload without owning its state. Guarded on
        // a real change (SwiftUI may re-run the body for unrelated reasons) and on `initial:
        // false` so it refreshes in place instead of dropping back to the loading phase.
        .onChange(of: refreshToken) { old, new in
            guard new != old else { return }
            // Same path as the phone header's button, so the sidebar affordance cannot
            // be silently swallowed by an in-flight poll either.
            Task { await manualRefresh() }
        }
        // The sidebar's Read-all button bumps `readAllToken` for the same reason refresh does.
        .onChange(of: readAllToken) { old, new in
            guard new != old else { return }
            Task { await markAllRead() }
        }
        // A filter typed in Inbox has no meaning in Saved, and leaving it set would greet the
        // just-selected section with "No matches", which reads as a bug. Only the page's OWN
        // field: a host's sidebar search (`searchText`) is the reader's and outlives the switch.
        .onChange(of: showingSaved) { _, saved in
            localSearch = ""
            if saved {
                cancelReadTasks()
                replyJump.clearPending()
                jumpFetchTask?.cancel()
                jumpFetchTask = nil
                highlightedReplyID = nil
            } else {
                readTracker.resetBackoff()
            }
        }
        // When unfolding/folding or resizing across compact <-> regular, bubbles change width
        // and height so additional unread rows may enter view; sweep once layout settles.
        .onChange(of: hSizeClass) { _, _ in
            schedulePostLayoutReadSweep()
        }
        // An inherited sidebar query opens the compact editor. Keep that editing intent
        // after the final backspace; only the explicit close action dismisses the field.
        .onChange(of: offersOwnSearch && !search.isEmpty, initial: true) { _, inheritedQuery in
            if inheritedQuery { searchOpen = true }
        }
        // A new search (or clearing it) starts from the newest window again, and ends the
        // previous query's search of older history. On the page, not the feed: from "No
        // matches" the feed is unmounted, and a reset inside it would miss the clear.
        // Skip resetting `renderLimit` when search was cleared specifically to jump to a
        // quoted reply parent that sat past `renderWindow`.
        .onChange(of: search) { _, new in
            if replyJump.shouldResetRenderLimitOnSearchChange(newSearch: new) {
                renderLimit = Self.renderWindow
            }
            feedVisibility.olderFetch?.cancel()
            searchedOlderWithoutMatch = nil
            feedVisibility.olderFetch = nil
            feedVisibility.pageRequested = false
            searchingOlder = false
            // During a search only the reader's own arrival at the top searches older
            // history: a short result list shows the sentinel at once, which asks nothing.
            feedVisibility.pageArmed = new.isEmpty
        }
        // Reset the expanded render window, unread-rule capture, and read-retry backoff when
        // going to `.background` or leaving the tab so returning never remounts hundreds of
        // eager rows, never reuses a stale unread rule, and retries failed mark-reads at once.
        .onChange(of: scenePhase) { _, phase in
            if !phase.mountsChat {
                trimWindowForOffscreen()
                unreadRuleCaptured = false
                hasLoadedLiveThisVisit = false
                reopenUnreadToken = 0
                followBottomToken = 0
                feedVisibility.followHold = nil
                suppressNextFeedTipScroll = false
                cancelReadTasks()
                replyJump.clearPending()
                highlightedReplyID = nil
                jumpFetchTask?.cancel()
                jumpFetchTask = nil
            }
            readTracker.resetBackoff()
            if phase == .active, isTabActive, !showingSaved {
                markVisibleUnreadIfNeeded()
                if loadFailures > 0 { pollWake.wakeIfSleepingLonger(than: 0) }
            }
        }
        .onChange(of: isTabActive, initial: true) { _, active in composerKeyboard.tracking = active }
        .onChange(of: isTabActive) { _, active in
            if !active {
                trimWindowForOffscreen()
                unreadRuleCaptured = false
                hasLoadedLiveThisVisit = false
                reopenUnreadToken = 0
                followBottomToken = 0
                feedVisibility.followHold = nil
                suppressNextFeedTipScroll = false
                cancelReadTasks()
                replyJump.clearPending()
                highlightedReplyID = nil
                jumpFetchTask?.cancel()
                jumpFetchTask = nil
            }
            readTracker.resetBackoff()
        }
        // The "Gram ›" pill: Read all, the agents seen in Gram, and the shared queue.
        .sheet(isPresented: $showingAgentsSheet) { agentsSheet }
        // Paperclip → the shared attach sheet and pickers; picks stage straight into
        // `attachedFiles` under the shared size and count limits.
        .composerAttachPicker(
            isPresented: $showAttachSheet, loading: $loadingPhoto,
            room: { ComposerStaging.maxAttachments - attachedFiles.count }
        ) { outcome in
            let picked = outcome.files.map {
                ComposerAttachment(name: $0.name, mime: $0.mime,
                                   isImage: $0.mime.hasPrefix("image/"), staged: $0.staged)
            }
            attachedFiles += picked
            // Upload at once, so Send only has to post them.
            uploader.start(picked, client: client, into: $attachedFiles)
            sendError = outcome.note
        }
        // A tapped file chip opens through the shared viewer (GramFileViewer.swift):
        // HTML/SVG in the in-app web viewer, everything else in QuickLook.
        .gramFileViewer($preview)
        // Explicit "Save to Files…" (from a file chip's context menu): export through
        // the system document picker so the file lands where the owner picks — the real
        // Finder ~/Documents / ~/Downloads on Mac, the Files picker on iPhone/iPad.
        // QuickLook's own "Save to Files" resolves to the hidden app-sandbox container
        // on the Designed-for-iPad Mac build, so saves there appear to vanish.
        .sheet(item: $exportFile) { export in
            FileExportPicker(url: export.url) {
                // asCopy already copied it to the chosen location; drop our temp.
                try? FileManager.default.removeItem(at: export.dir)
                exportFile = nil
            }
            .ignoresSafeArea()
        }
        .onPreferenceChange(ChatCoveredKey.self) { gramCovered = $0 }
        // Gram is a persistent tab: coming back picks up the uploads leaving it stopped,
        // and waits again on a download the reader started before leaving (#574): its ring
        // is back on the card and the file opens when it lands.
        .onAppear {
            uploader.resume()
            followHeldDownload()
        }
        .onDisappear {
            // Gram went off screen: the next time it shows, the "N unread" rule is captured
            // afresh instead of staying on a message read during this visit.
            unreadRuleCaptured = false
            hasLoadedLiveThisVisit = false
            reopenUnreadToken = 0
            followBottomToken = 0
            feedVisibility.followHold = nil
            suppressNextFeedTipScroll = false
            cancelReadTasks()
            readTracker.resetBackoff()
            // Stop WAITING on the reader's download, never the download (#574: this used to
            // cancel it, so a switch to Agents lost it). It keeps running in the store and
            // lands in the cache; a wait left running would present the viewer or the export
            // picker over another tab, and strand a temp file after the viewer's cleanup ran.
            heldWait?.cancel()
            heldWait = nil
            replyJump.clearPending()
            highlightedReplyID = nil
            jumpFetchTask?.cancel()
            jumpFetchTask = nil
            // Leaving Gram stops its attachments' uploads (a send already waiting on one
            // keeps it); `onAppear` resumes them.
            uploader.pause()
            // Staged attachment bytes are deliberately NOT removed here. Gram is a
            // persistent tab (see HerdrApp's TabView), so `onDisappear` fires on a
            // plain tab switch while this view's `@State` — including the chips in
            // `attachedFiles` — survives. Unlinking here would delete the bytes of an
            // attachment still shown in the composer, and make its retry unfixable.
            // The staged bytes are released on chip-X, after a successful send, and
            // for a killed session by the next launch's staging sweep.
        }
        // Don't let a swipe-down (the new sheet dismissal) abandon an in-flight send
        // or a photo load mid-way — the chunked upload would keep running off-screen.
        .interactiveDismissDisabled(sending || loadingPhoto)
    }

    // MARK: - Layout roots

    /// The page's coordinate space: the floating header's bottom edge and the feed's rows are
    /// compared in it (`onFeedPlacementChange(visibleTop:)`).
    static let feedPageSpace = "gram-page"

    /// Shared layout root for both compact (iPhone / iPhone Duo cover) and regular (iPhone Duo
    /// unfolded / iPad / Mac) widths. Keeping `content`, `measuredBanner` and `composer` under
    /// one SwiftUI structural identity ensures compact <-> regular transitions never tear down
    /// `WindowedBottomFeed` or let an outgoing branch's `onDisappear` clobber the shared
    /// `feedVisibility` and `didInitialScroll` state.
    ///
    /// `conversationColumn()` and `conversationColumnResizer()` both gate on `sizeClass == .regular`
    /// internally (`ConversationColumn.swift`), so compact width keeps its full-width layout with
    /// no handles, while regular width shares Chat's resizable conversation column (#541).
    private var feedBody: some View {
        VStack(spacing: 0) {
            content
                // Under the floating header: its trailing controls sit at the column's edge,
                // and stay tappable there; the readout shows below it.
                .conversationColumnResizer(.gram, readoutTop: headerBottom)
                .gramFloatingHeader {
                    headerBar
                        .conversationColumn()
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .named(Self.feedPageSpace)).maxY
                        } action: { if abs($0 - headerBottom) > 0.5 { headerBottom = $0 } }
                }
            // The banner and composer share the feed's column on regular width (full width on compact).
            measuredBanner
                .conversationColumn()
            composer
                .environment(\.composerEditorRoom, composerRoom)
                .conversationColumn()
                // The composer must ALWAYS fit: it holds the only way to send. Without a
                // priority it is just another default-priority row, so when attachments add
                // the chips strip and the progress block the stack's minimum can exceed the
                // window - and a VStack overflows rather than clipping, putting the send
                // button below the bottom edge, and with no keyboard send the composer
                // becomes unreachable.
                //
                // This used to claim the split-view host anchors that overflow at the top.
                // It does not, and never did — cited line 1885 was `.tint(Palette.brand)`.
                // `TerminalHomeView.iPadLayout`'s detail closure adds NO frame, so an
                // oversized page is reported oversized and the excess is split between
                // top and bottom. A round of PR #269 briefly added a top-anchoring
                // `.frame(maxWidth:maxHeight:alignment:.topLeading)` there; I described it
                // as causing exactly the failure above, and that was wrong too. A frame
                // given only MAXIMUM constraints reports the child's own size when the
                // child exceeds the proposal, so it neither clamped the overflow nor
                // re-anchored it. Cited by SYMBOL deliberately: the line number was stale
                // on the day it was written and shifted again twice since.
                .layoutPriority(1)
                // Above the feed: the @-mention list floats up over the messages.
                .zIndex(1)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if abs($0 - pageHeight) > 0.5 { pageHeight = $0 } }
        .coordinateSpace(.named(Self.feedPageSpace))
    }

    @ViewBuilder
    private var headerBar: some View {
        if hSizeClass == .regular {
            iPadHeader
        } else {
            header
        }
    }

    /// The banner in a stack that reports its height, 0 included (an empty view would not).
    private var measuredBanner: some View {
        VStack(spacing: 0) { bannerView }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if abs($0 - bannerHeight) > 0.5 { bannerHeight = $0 } }
    }

    /// iPad / Mac: the same avatar group and "Gram ›" pill as the phone, centred at the top
    /// of the column, and at the right the phone's glass capsule: Saved alone while the
    /// host's sidebar owns search (`searchText`), search and Saved for a host that does not.
    private var iPadHeader: some View {
        VStack(spacing: 8) {
            ZStack {
                headerIdentity
                HStack {
                    Spacer(minLength: 0)
                    headerTrailing
                }
            }
            if offersOwnSearch, searchFieldIsOpen { searchField.frame(maxWidth: 420) }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .topEdgeClearance(base: 8, rowHeight: 44)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity)
    }

    /// The header's inline field, shared with the terminal pane (`InlineSearchField`).
    /// No match counter or chevrons: Gram FILTERS the list rather than walking matches,
    /// so the result count is the list itself.
    private var searchField: some View {
        InlineSearchField(
            placeholder: "Search messages",
            text: searchBinding,
            focus: $searchFocused,
            matches: nil,
            onNext: nil,
            onPrevious: nil,
            identifierPrefix: "gram-search"
        )
    }

    private var canFilter: Bool { showingSaved || phase == .loaded }

    /// Shared state does not imply a visible sidebar: compact layouts own their controls.
    private var offersOwnSearch: Bool {
        canFilter && (searchText == nil || hSizeClass != .regular)
    }

    /// Opens the field and takes focus, or closes it and clears the term — clearing is
    /// what restores the unfiltered list, so a hidden field can never leave the list
    /// silently filtered.
    private func toggleSearch() {
        if searchFieldIsOpen {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                searchOpen = false
                search = ""
            }
            searchFocused = false
        } else {
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                searchOpen = true
            }
            searchFocused = true
        }
    }

    /// Command-F opens search or focuses the visible field. Only a regular-width host
    /// supplying shared search state owns the sidebar shortcut instead.
    private var gramKeyboardShortcuts: some View {
        Button("Find in Gram") {
            if searchFieldIsOpen { searchFocused = true } else { toggleSearch() }
        }
        .keyboardShortcut("f", modifiers: .command)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
        .disabled(!offersOwnSearch)
    }

    /// A load error / send error, shown ABOVE the composer in every phase — the
    /// composer is enabled in all states, so a failure must be visible in all states
    /// (empty inbox, pre-deploy daemon, or a loaded list alike). A manual refresh's outcome
    /// comes before a poll's `refreshNote`: its progress and success ("Refreshing…", "Up to
    /// date", "Refreshed") are not failures and take a neutral line without the failure dot;
    /// its failure takes a failure line, already spoken by `acknowledge`.
    @ViewBuilder
    private var bannerView: some View {
        let bannerText = sendError ?? markAllNote ?? manualRefreshState.announcement ?? refreshNote
        ZStack {
            if let text = sendError ?? markAllNote {
                bannerLine(FieldErrorLine(text))
            } else if let text = manualRefreshState.failure {
                bannerLine(FieldErrorLine(text, announces: false).accessibilityIdentifier("gram-refresh-status"))
            } else if let text = manualRefreshState.statusText {
                bannerLine(refreshStatusText(text).accessibilityIdentifier("gram-refresh-status"))
            } else if let text = refreshNote {
                bannerLine(FieldErrorLine(text))
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: bannerText)
    }

    /// One banner line: inset and faded in/out. Padding sits on the line, not the stack, so
    /// an empty banner takes no space.
    private func bannerLine(_ line: some View) -> some View {
        line
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.top, DesignTokens.Space.stackMedium)
            .transition(AppMotion.opacityTransition)
    }

    /// A manual refresh's neutral status ("Refreshing…", "Up to date", "Refreshed"): dim
    /// plain text, no failure dot. Spoken by `acknowledge`, not by this view, so VoiceOver
    /// hears it whether or not the line is on screen.
    private func refreshStatusText(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(DesignTokens.Text.PillDetail.size, DesignTokens.Text.PillDetail.weight))
            .foregroundStyle(Palette.textDim)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Header

    /// The phone's nav bar: a glass back capsule with the amber unread count on the left
    /// (the count alone when this is a tab rather than a cover), the senders' avatar group
    /// over the "Gram ›" pill in the middle, and one glass capsule with search and Saved on
    /// the right. The search field opens as its own row under the bar.
    private var header: some View {
        VStack(spacing: 8) {
            ZStack {
                headerIdentity
                HStack(alignment: .center) {
                    headerLeading
                    Spacer(minLength: 0)
                    headerTrailing
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: unreadCount)
            }
            if offersOwnSearch, searchFieldIsOpen {
                searchField
                    .transition(AppMotion.searchBarTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: searchFieldIsOpen)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        // Off the glass on iPhone Duo's cover, whose status bar is on the side (top inset 0).
        .topEdgeClearance(base: 4, rowHeight: 44)
        .padding(.bottom, 8)
    }

    /// The unread count, when there is one.
    @ViewBuilder
    private var headerLeading: some View {
        if unreadCount > 0 {
            unreadCountText
                .padding(.horizontal, 13)
                .frame(minWidth: 44, minHeight: 44)
                .gramGlass(Capsule())
                .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                .accessibilityLabel("\(unreadCount) unread")
                .accessibilityIdentifier("gram-unread-count")
        }
    }

    private var unreadCountText: some View {
        Text(verbatim: "\(unreadCount)")
            .font(Typography.app(17, .medium))
            .monospacedDigit()
            .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
            .foregroundStyle(Palette.waiting)
    }

    /// Search (when there is something to filter), prompt history (compact), and Inbox / Saved.
    private var headerTrailing: some View {
        HStack(spacing: 0) {
            if hSizeClass != .regular, let promptLog, let promptLogOpener {
                PromptLogToolbarButton(
                    store: promptLog,
                    client: client,
                    opener: promptLogOpener,
                    inSectionBar: false,
                    identifier: "gram-prompt-log-button"
                )
            }
            if offersOwnSearch {
                InlineSearchToggle(isOpen: searchFieldIsOpen, identifier: "gram-search",
                                   target: CGSize(width: 40, height: 44)) { toggleSearch() }
            }
            // A filled bookmark means the Saved section is showing.
            Button {
                AppHaptics.selection()
                withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) { showingSaved.toggle() }
            } label: {
                Image(systemName: showingSaved ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(showingSaved ? Palette.brand : Palette.text)
                    .contentTransition(AppMotion.symbolReplace(reduceMotion: reduceMotion))
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("Saved")
            .accessibilityIdentifier("gram-saved-toggle")
            .accessibilityAddTraits(showingSaved ? .isSelected : [])
        }
        .padding(.horizontal, 2)
        .gramGlass(Capsule())
    }

    /// The pill's word: "Saved" while the Saved list shows on iPhone, where the bookmark toggle
    /// is the only other sign of it. On iPad/Mac the sidebar's selected row already says so.
    private var headerTitle: String {
        showingSaved && hSizeClass != .regular ? "Saved" : "Gram"
    }

    /// The most recent distinct agent senders' avatars over the "Gram ›" pill (or "Saved ›",
    /// see `headerTitle`), which opens the agents sheet (Read all, the agents seen in Gram,
    /// the shared queue).
    private var headerIdentity: some View {
        Button { showingAgentsSheet = true } label: {
            VStack(spacing: -6) {
                GramAvatarCluster(names: messages.filter(\.isFromAgent).map(\.from))
                    .accessibilityHidden(true)
                HStack(spacing: 2) {
                    Text(headerTitle)
                        .font(Typography.app(13, .semibold))
                        .foregroundStyle(Palette.text)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Palette.textFaint)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .frame(height: 24)
                .gramGlass(Capsule())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The Button stays the accessibility element (button trait, label "Gram" or "Saved");
        // hiding the avatars and chevron keeps the label to the pill's word.
        .accessibilityLabel(headerTitle)
        .accessibilityHint("Shows the agents in Gram and Read all")
        .accessibilityIdentifier("gram-header-pill")
    }

    /// Who Gram can write to: recent senders first, then the rest of the roster.
    private var gramAgents: [GramRecipient] {
        GramRecipients.build(messages: messages, roster: roster, localMachine: localMachine)
    }

    /// The pill's sheet: Read all (and Refresh), then who to write to — an agent seen in
    /// Gram or the shared queue. Choosing one puts that agent's "@name" at the start of the
    /// draft (or takes it off, for the queue) and closes it.
    private var agentsSheet: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await markAllRead() }
                    } label: {
                        Label("Read all", systemImage: "envelope.open")
                    }
                    .disabled(markingAllRead || unreadCount == 0)
                    .accessibilityLabel("Read all")
                    .accessibilityValue(unreadCount > 0 ? "\(unreadCount) unread" : "")
                    Button {
                        Task { await manualRefresh() }
                    } label: {
                        HStack {
                            Label("Refresh", systemImage: "arrow.clockwise")
                            Spacer(minLength: 0)
                            if manualRefreshing { Spinner() }
                        }
                    }
                    .disabled(manualRefreshing)
                    .accessibilityLabel("Refresh")
                    // The sheet covers the banner, so the outcome shows here, where Refresh
                    // was tapped (herdrup#1010), a failure included (herdrup#1029).
                    if let text = manualRefreshState.failure {
                        FieldErrorLine(text, announces: false)
                            .accessibilityIdentifier("gram-sheet-refresh-status")
                    } else if let text = manualRefreshState.statusText {
                        refreshStatusText(text)
                            .accessibilityIdentifier("gram-sheet-refresh-status")
                    }
                }
                Section("Write to") {
                    let shared = sharedNames
                    ForEach(gramAgents) { agent in
                        Button {
                            address(agent)
                            showingAgentsSheet = false
                        } label: {
                            HStack(spacing: 12) {
                                GramAvatar(name: agent.from, size: 32)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: agentTitle(agent, shared: shared))
                                        .font(Typography.app(16, .semibold))
                                        .foregroundStyle(Palette.text)
                                    if let machine = agent.machine, !shared.contains(agent.name.lowercased()) {
                                        Text(verbatim: machine)
                                            .font(Typography.app(13))
                                            .foregroundStyle(Palette.textDim)
                                    }
                                }
                                Spacer(minLength: 0)
                                if isAddressed(agent) {
                                    Image(systemName: "checkmark").foregroundStyle(Palette.brand)
                                }
                            }
                        }
                        .accessibilityIdentifier("gram-recipient-\(agentKey(agent, shared: shared))")
                    }
                    Button {
                        addressQueue()
                        showingAgentsSheet = false
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "tray.and.arrow.down")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Palette.textDim)
                                .frame(width: 32, height: 32)
                                .background(Palette.surfaceRaised, in: Circle())
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Shared queue")
                                    .font(Typography.app(16, .semibold))
                                    .foregroundStyle(Palette.text)
                                Text("Any agent can grab it")
                                    .font(Typography.app(13))
                                    .foregroundStyle(Palette.textDim)
                            }
                            Spacer(minLength: 0)
                            if isAddressed(nil) {
                                Image(systemName: "checkmark").foregroundStyle(Palette.brand)
                            }
                        }
                    }
                    .accessibilityIdentifier("gram-recipient-queue")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .navigationTitle("Gram")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingAgentsSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// The badge and the Read-all control read the WHOLE store's count, which the
    /// daemon sends: counting the loaded window would hide Read-all exactly when every
    /// unread message is older than the first page, and would disagree with the tab
    /// badge, which already comes from the inbox. Optimistic posts are the owner's own
    /// and never unread, so they are not added here.
    private var unreadCount: Int { inboxStore.inbox.unreadCount }

    // MARK: - Content

    private var content: some View {
        Group {
            if showingSaved { savedContent } else { inboxContent }
        }
        // Let a drag on the message feed dismiss the keyboard too, so the composer
        // never gets stuck covering the tab bar with no way out.
        .scrollDismissesKeyboard(.interactively)
    }

    /// Shown when the list HAS rows but the active search matches none of them. A distinct
    /// state from "nothing here yet": a blank scroll after typing reads as an empty inbox,
    /// which is the bug the agents list already avoids the same way.
    ///
    /// `hasOlder` is passed IN because this view is shared with the Saved section, which is
    /// local and complete by construction: there "No matches" is the whole answer. In the
    /// inbox a search covers the LOADED messages (the daemon has no search), so while older
    /// history exists it says so and offers the bounded search of older pages that reaching
    /// the top of a result list runs (`searchOlderMessages`).
    private func noMatches(hasOlder: Bool, loadedCount: Int) -> some View {
        centered {
            VStack(spacing: 8) {
                Image(systemName: hasOlder && pageError != nil ? "exclamationmark.triangle" : "magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(Palette.textFaint)
                if hasOlder {
                    Text("No matches in recent messages")
                        .font(Typography.app(15, .medium))
                        .foregroundStyle(Palette.textDim)
                    Text(pageError.map { "\($0) Nothing in the \(loadedCount) loaded matches “\(search)”." }
                         ?? "Nothing in the \(loadedCount) most recent messages matches “\(search)”.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textFaint)
                        .multilineTextAlignment(.center)
                    Button { searchOlderMessages() } label: {
                        Text(searchingOlder ? "Searching older messages…" : "Search older messages")
                    }
                    .buttonStyle(.capsule(.filled, busy: searchingOlder))
                    .disabled(searchingOlder)
                    .padding(.top, 6)
                    .accessibilityIdentifier("gram-search-older")
                } else {
                    Text("No matches")
                        .font(Typography.app(15, .medium))
                        .foregroundStyle(Palette.textDim)
                    Text("Nothing in this list matches “\(search)”.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textFaint)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 32)
        }
    }

    /// The Saved section: locally-kept copies of bookmarked messages. Rendered from the local
    /// store (independent of the poll), so a saved message survives even after the original is
    /// deleted from the server. Read like the inbox: oldest at the top, opening at the newest,
    /// drawn a window at a time (`GramSavedFeed`).
    @ViewBuilder
    private var savedContent: some View {
        if savedGrams.saved.isEmpty {
            centered {
                VStack(spacing: 8) {
                    Image(systemName: "bookmark")
                        .font(.system(size: 28))
                        .foregroundStyle(Palette.textFaint)
                    Text("No saved messages yet")
                        .font(Typography.app(15, .medium))
                        .foregroundStyle(Palette.textDim)
                    Text("Tap the bookmark on a message to keep it here.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textFaint)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 32)
            }
        } else if visibleSaved.isEmpty {
            // Saved is local and complete: there is nothing older to search.
            noMatches(hasOlder: false, loadedCount: savedGrams.saved.count)
        } else {
            GramSavedFeed(
                saved: visibleSaved,
                search: search,
                headerBottom: headerBottom,
                newestToken: newestToken,
                isTabActive: isTabActive,
                downloadingFileFor: downloadingFileFor,
                downloadBytes: downloadBytes,
                onOpenFile: { s in openFile(id: s.id, expectedBytes: Self.expectedFileBytes(for: s.file?.size ?? 0)) },
                onSaveFile: { s in saveFile(id: s.id, expectedBytes: Self.expectedFileBytes(for: s.file?.size ?? 0)) },
                onCancelDownload: { s in cancelDownload(id: s.id) },
                // UNSAVE DOES NOT EVICT. Unsaving stops keeping the message in the Saved
                // tab; the message itself may still be in the inbox, and discarding its
                // bytes here would re-download the next open — defeating the feature.
                // Bytes go on DELETE (the message is gone), on sign-out, or by the LRU ceiling.
                onUnsave: { s in savedGrams.remove(s.id) }
            )
        }
    }

    /// `phase`, corrected for a warm store.
    ///
    /// `phase` is `@State`, so on iPad it resets to `.loading` on every remount (the
    /// page is rebuilt inside the detail column's `switch selectedTab`). `load()` puts
    /// it right, but SwiftUI starts a `.task` only AFTER the first body evaluation, so
    /// the body runs once with `.loading` and would flash a spinner over a list that
    /// is already in hand. Deriving the render from the STORE removes the dependency
    /// on when `.task` first runs, which is the difference between "renders the
    /// previous list immediately" — what the design claims — and "within one
    /// main-actor turn".
    private var effectivePhase: LoadPhase {
        if case .loading = phase, inboxStore.inbox.hasLoaded { return .loaded }
        return phase
    }

    private var inboxContent: some View {
        ZStack {
            switch effectivePhase {
            case .loading:
                GramFeedSkeleton()
                    .transition(AppMotion.opacityTransition)
                    .accessibilityIdentifier("gram-loading")
            case .unavailable(let message):
                centered {
                    VStack(spacing: 12) {
                        Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                            .font(.system(size: 28))
                            .foregroundStyle(Palette.textFaint)
                        Text(message)
                            .font(Typography.app(14))
                            .foregroundStyle(Palette.textDim)
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await load(initial: true) } }
                            .buttonStyle(.capsule(.filled))
                    }
                    .padding(.horizontal, 32)
                }
                .transition(AppMotion.opacityTransition)
            case .loaded where messages.isEmpty && !shouldShowSetupCard:
                centered {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.system(size: 28))
                            .foregroundStyle(Palette.textFaint)
                        Text("No messages yet")
                            .font(Typography.app(15, .medium))
                            .foregroundStyle(Palette.textDim)
                        Text("Agents you message, and their replies, appear here.")
                            .font(Typography.app(13))
                            .foregroundStyle(Palette.textFaint)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 32)
                }
                .transition(AppMotion.opacityTransition)
            // Must sit ABOVE `case .loaded:` — Swift evaluates cases in order, so below it this
            // is unreachable. `!messages.isEmpty` is load-bearing: an EMPTY inbox showing the setup
            // card falls through to `case .loaded:` (the case above needs `!shouldShowSetupCard`),
            // and without it one keystroke would replace the only affordance telling the owner how
            // to give their agents gram with "No matches" about a list that never had rows.
            case .loaded where !search.isEmpty && !messages.isEmpty && visibleMessages.isEmpty:
                noMatches(hasOlder: inboxStore.inbox.nextCursor != nil, loadedCount: messages.count)
                    .transition(AppMotion.opacityTransition)
            case .loaded:
                inboxLoadedFeed
                    .transition(AppMotion.opacityTransition)
            }
        }
        .animation(AppMotion.fade(reduceMotion: reduceMotion), value: effectivePhase)
    }

    private var inboxLoadedFeed: some View {
        let allMessages = messages
        let visible = Self.filterMessages(allMessages, search: search)
        let entries = GramFeedEntry.entries(
            oldestFirst: Array(visible.prefix(renderLimit).reversed()),
            unreadRule: unreadRule.map { ($0.messageID, $0.count) }
        )
        let needsFallbackLookup = entries.contains {
            $0.message.replyTo != nil && $0.message.replyPreview == nil
        }
        let fallbackLookup: [String: GramMessage] = needsFallbackLookup
            ? Dictionary(allMessages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            : [:]
        let showsSetup = !setupCardDismissed && !allMessages.contains(where: \.isFromAgent)
        return ScrollViewReader { feed in
            // Given only the newest `renderLimit` messages (`entries`, see
            // `WindowedBottomFeed` on why the stack is eager and windowed); older loaded ones are
            // revealed by the top sentinel without a fetch.
            WindowedBottomFeed(
                feed: feed,
                items: entries,
                spacing: 0,
                showsSentinel: visible.count > renderLimit || inboxStore.inbox.nextCursor != nil,
                bottomID: Self.feedBottomID,
                feedID: "gram-feed",
                messagesID: "gram-feed-messages",
                messagesValue: "\(visible.count) messages",
                column: .conversation(probe: "gram-column"),
                visibleTop: headerBottom,
                search: search,
                visibility: feedVisibility,
                appearance: $feedAppearance,
                landed: $didInitialScroll,
                anchorID: $pageAnchorID,
                newestRequest: newestToken,
                openRequest: reopenUnreadToken,
                followBottomRequest: followBottomToken,
                onOpen: {
                    if inboxStore.inbox.isMissingUnread {
                        await loadUnreadIntoWindow()
                        // Left while loading: `onDisappear` reset the capture, and the next
                        // appearance must load and capture again rather than find a rule
                        // taken from a partial window.
                        guard !Task.isCancelled else { return }
                        captureUnreadRule()
                    } else if !unreadRuleCaptured || unreadRule == nil {
                        captureUnreadRule()
                    }
                    drawUnreadOpenTarget()
                },
                // At the first unread message when there is one, else at the newest.
                openAt: unreadOpenTarget,
                onLanded: feedLanded,
                // Read when it is ON SCREEN, once the feed has landed where it opens.
                onRowSeen: { entry in markReadIfNeeded(entry.message) },
                onSentinelArrival: requestOlderPage,
                onBottomReached: {
                    showingNewMessages = false
                    trimWindowIfAtBottom(feed: feed)
                    markVisibleUnreadIfNeeded()
                },
                onLeave: { showingNewMessages = false },
                // Only while the composer is one row (see `composerAtRest`).
                followsShrink: { composerAtRest },
                // During a search the next feed waits for the reader to bring the sentinel in
                // (see the page's `onChange(of: search)`).
                armedOnReturn: { search.isEmpty },
                // Not into another search of older pages: that is bounded per arrival, and a
                // result list that fits on screen would otherwise walk the whole store.
                chainsAfterAnchor: { search.isEmpty || hasHiddenOlder },
                // When clearing search to reveal a quoted reply parent, skip the default
                // scroll-to-newest loop so the reply jump owns the scroll position.
                shouldScrollOnSearchChange: { newSearch in
                    replyJump.shouldScrollToNewestOnSearchChange(newSearch: newSearch)
                },
                isMounted: isTabActive,
                sentinel: { inboxSentinel },
                row: { index, entry in inboxRow(index: index, entry: entry, fallbackLookup: fallbackLookup) },
                footer: { if showsSetup { setupCard.padding(.top, 14) } }
            )
            // Follow a NEW message in only when the reader is at the bottom or just sent it;
            // otherwise offer the "New messages" button. Keyed on the unfiltered newest
            // message, and only when it is newer than the last one, so a delete or an older
            // page never moves the reader (a search change scrolls on its own, in the feed).
            .onChange(of: feedTip) { old, new in
                guard didInitialScroll, let new,
                      GramReadTracker.isNewerTip(
                          oldID: old?.id,
                          oldUnixMs: old?.createdUnixMs,
                          newID: new.id,
                          newUnixMs: new.createdUnixMs
                      ) else { return }
                if suppressNextFeedTipScroll {
                    suppressNextFeedTipScroll = false
                    return
                }
                if GramReadTracker.shouldFollowNewTip(
                    atBottom: feedVisibility.atBottom,
                    followingBottom: feedVisibility.followingBottom,
                    isPendingPost: pendingPosts.contains(where: { $0.id == new.id })
                ) {
                    requestFollowBottom()
                } else {
                    showingNewMessages = true
                }
            }
            // Jump smoothly to a referenced message when a quoted reply header is tapped,
            // then highlight it briefly with a neutral tint. Consumes `pendingTargetID` on
            // entry so remounting the feed (e.g. returning from Saved) never replays it.
            .task(id: replyJump.jumpToken) {
                guard replyJump.jumpToken > 0, let targetID = replyJump.consumePendingTarget() else { return }
                replyJumpInFlight = true
                defer { replyJumpInFlight = false }
                // Let a newly widened render window mount the target row before scrolling.
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(AppMotion.smooth(reduceMotion: reduceMotion)) {
                    feed.scrollTo(targetID, anchor: .center)
                }
                highlightReplyToken += 1
                let token = highlightReplyToken
                withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
                    highlightedReplyID = targetID
                }
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                guard !Task.isCancelled, highlightReplyToken == token else { return }
                withAnimation(AppMotion.fade(reduceMotion: reduceMotion)) {
                    highlightedReplyID = nil
                }
            }
            .overlay(alignment: .bottom) {
                ZStack {
                    if showingNewMessages {
                        Button {
                            showingNewMessages = false
                            withAnimation(AppMotion.fade(reduceMotion: reduceMotion, duration: 0.25)) {
                                feed.scrollTo(Self.feedBottomID, anchor: .bottom)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 13, weight: .semibold))
                                Text("New messages")
                            }
                        }
                        .buttonStyle(.capsule())
                        .padding(.bottom, 10)
                        .transition(AppMotion.floatingPillTransition(reduceMotion: reduceMotion))
                        .accessibilityIdentifier("gram-new-messages")
                    }
                }
                .animation(AppMotion.smooth(reduceMotion: reduceMotion), value: showingNewMessages)
            }
            // The first page kept from the last launch is on screen until the first load lands.
            .overlay(alignment: .top) {
                CachedContentBadge.shown(showingCached, identifier: "gram-updating").padding(.top, headerBottom)
            }
            // Same path as the buttons: a pull that lands inside a poll must not be
            // swallowed either.
            .refreshable { await manualRefresh() }
            }
    }

    /// The inbox feed's top sentinel: the feed is oldest-first and opens at the bottom, so it
    /// comes on screen only when the reader scrolls up past the oldest loaded message, which is
    /// exactly when the next page is worth fetching (see `requestOlderPage`). A failed page says
    /// so and becomes a tap target, instead of spinning forever with nothing left to re-trigger
    /// it. During a search the same arrival searches older pages for matches
    /// (`loadOlderMatches`), and the sentinel says so; it is a tap target then too, since a
    /// result list that fits on screen cannot be scrolled to bring it in.
    private var inboxSentinel: some View {
        Button {
            // A tap retries a failed page, or searches older pages: a fresh,
            // reader-asked fetch.
            pageError = nil
            feedVisibility.pageArmed = true
            requestOlderPage()
        } label: {
            HStack(spacing: 8) {
                if let pageError {
                    GramPageFailureLabel(message: pageError)
                } else if sentinelSearchesOlder && !searchingOlder {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                    // Names both ways: a short result list cannot be scrolled.
                    // After a bounded search found nothing older: true even with
                    // matches from the newer messages shown below.
                    Text(searchedOlderWithoutMatch.map {
                        "No older matches in \($0) messages. Tap or scroll up to search further"
                    } ?? "Tap or scroll up to search older messages")
                } else {
                    Spinner()
                    Text(sentinelSearchesOlder ? "Searching older messages…" : "Loading older messages…")
                }
            }
            .font(Typography.app(12))
            .foregroundStyle(Palette.textFaint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
        .buttonStyle(.plain)
        .disabled(pageError == nil && !(sentinelSearchesOlder && !searchingOlder))
        .accessibilityIdentifier("gram-loading-older")
    }

    /// One inbox feed row with what draws above it: its time separator and the unread rule.
    private func inboxRow(index: Int, entry: GramFeedEntry, fallbackLookup: [String: GramMessage]) -> some View {
        let replyPreview = entry.message.resolvedReplyPreview(in: fallbackLookup)
        return GramFeedRow(index: index, entry: entry) {
            stableRows.adopt(GramRow(
                message: entry.message,
                isDownloadingFile: downloadingFileFor == entry.message.id,
                downloadProgress: downloadingFileFor == entry.message.id ? downloadBytes : nil,
                // Not before the feed has landed where it opens: the
                // first layout passes through the top rows, never seen.
                feedLanded: didInitialScroll,
                visibleTop: headerBottom,
                appearance: feedAppearance,
                isSaved: savedGrams.isSaved(entry.message.id),
                expandedSegments: expandedTexts[entry.id] ?? [],
                fontScale: uiFontScale,
                onOpenFile: { openFile(id: entry.message.id, expectedBytes: Self.expectedFileBytes(for: entry.message.file?.size ?? 0)) },
                onSaveFile: { saveFile(id: entry.message.id, expectedBytes: Self.expectedFileBytes(for: entry.message.file?.size ?? 0)) },
                onCancelDownload: { cancelDownload(id: entry.message.id) },
                onPrefetchImage: { await prefetchImage(entry.message) },
                onToggleSave: { savedGrams.toggle(entry.message) },
                onDelete: { delete(entry.message) },
                onSetExpanded: { segment, open in setExpanded(entry.id, segment: segment, open) },
                onReply: supportsGramReply ? { startReply(to: entry.message) } : nil,
                resolvedReplyPreview: replyPreview,
                isReplyHighlighted: highlightedReplyID == entry.message.id,
                onTapReplyPreview: replyPreview != nil ? { targetID in jumpToMessage(targetID) } : nil,
                replySwipeController: supportsGramReply ? replySwipeController : nil,
                startsGroup: entry.startsGroup,
                endsGroup: entry.endsGroup,
                localMachine: localMachine
            ))
            // A page render (a keystroke, a poll, another file's progress) skips
            // every row whose inputs are unchanged (`GramRow.==`).
            .equatable()
        }
    }

    private static let feedBottomID = "gram-feed-bottom"

    private func centered<V: View>(@ViewBuilder _ inner: () -> V) -> some View {
        VStack { Spacer(); inner(); Spacer() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The one-liner an agent runs to install the gram skill (from the fork's raw URL).
    private static let setupCommand =
        "curl -fsSL https://raw.githubusercontent.com/jerryfane/herdr/master/"
        + "skills/herdrup-gram-skill/SKILL.md --create-dirs "
        + "-o ~/.claude/skills/herdrup-gram-skill/SKILL.md"

    /// Show the "set up gram" card until an agent has actually messaged (proof the
    /// skill is in use) or the owner dismisses it.
    ///
    /// Reads the LOADED window on purpose, now that the window is a page. The store that
    /// most needs this card is the one where no agent ever replied, and requiring every
    /// page to be loaded would hide it there until the reader scrolled to the end. An
    /// agent reply sitting in an older page only costs a card that is one tap to
    /// dismiss; suppressing the card costs the reader the only instructions there are.
    private var shouldShowSetupCard: Bool {
        !setupCardDismissed && !messages.contains(where: \.isFromAgent)
    }

    /// A dismissable card teaching the owner how to give their agents the gram skill:
    /// the install command + a Copy button. Auto-hides once an agent messages.
    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Set up gram for your agents")
                        .font(Typography.app(15, .semibold))
                        .foregroundStyle(Palette.text)
                    Text("Paste this to your agents so they can message you here.")
                        .font(Typography.app(13))
                        .foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button { setupCardDismissed = true } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.textFaint)
                }
                .buttonStyle(.circle())
                .accessibilityLabel("Dismiss")
                .help("Dismiss")
            }
            Text(Self.setupCommand)
                .font(Typography.machine(11))
                .foregroundStyle(Palette.textDim)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Palette.groundMachine))
            Button {
                UIPasteboard.general.string = Self.setupCommand
                setupCommandCopied = true
            } label: {
                Text(setupCommandCopied ? "Copied ✓" : "Copy command")
            }
            .buttonStyle(.capsule(.filled, fullWidth: true))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.hairline, lineWidth: 1))
    }

    // MARK: - Composer

    /// The agent terminal's composer (`TerminalHomeView.replyBar`): one card holding the
    /// field, the paperclip, the mic and saved prompts, with send taking the saved-prompts
    /// place once there is something to send; same paddings. Mirrored rather than shared:
    /// the terminal's controls are woven into its own send, Ctrl and collapse state in
    /// HerdrApp.swift, so a common builder would have to change the terminal's behaviour.
    ///
    /// The recipient is in the text (mock D): "@name" sends to one agent, no "@" goes to the
    /// shared queue (`GramMention`, `draftAddress`). While an "@" is being typed at the caret,
    /// the matching agents are listed above the card; the addressing mention is drawn in the
    /// brand colour in the field. A draft that cannot be addressed (a leading "@" naming no
    /// agent, or a typed name several agents share) says why above the card and cannot be sent.
    @ViewBuilder
    private var composer: some View {
        let address = draftAddress
        let matches = mentionMatches
        let mentionOpen = mentionQueryOpen
        VStack(spacing: 0) {
            if matches.isEmpty, let hint = Self.hint(for: address.route) {
                Text(hint)
                    .font(Typography.app(12, .semibold))
                    .foregroundStyle(Palette.waiting)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .accessibilityIdentifier("gram-composer-hint")
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHintHeight = $0 }
                    .onDisappear { composerHintHeight = 0 }
            }
            if let replying = replyingTo {
                replyBanner(for: replying, explicitRecipient: effectiveExplicitRecipient(for: address.route))
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyBannerHeight = $0 }
                    .onDisappear { replyBannerHeight = 0 }
                    .transition(AppMotion.opacityTransition)
            } else if !attachedFiles.isEmpty, case .queue = address.route,
                      let preservedTo = attachmentRoute.preservedRecipient(forReplyTo: nil) {
                preservedRecipientBanner(to: preservedTo)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyBannerHeight = $0 }
                    .onDisappear { replyBannerHeight = 0 }
                    .transition(AppMotion.opacityTransition)
            }
            AdaptiveComposer(
                text: draft,
                isFocused: composerFocused,
                hasAccessory: !attachedFiles.isEmpty,
                showsLeading: composerKeyboard.isVisible && composerFocused,
                isRecording: draftDictating
            ) { editorHeight in
                ComposerTextField(
                    text: $draft,
                    isEnabled: !draftDictating,
                    isFocused: composerFocused,
                    onFocusChange: { composerFocused = $0 },
                    placeholder: replyingTo.map { "Reply to \($0.replyPlaceholderTarget)…" } ?? "Queue, or @ an agent…",
                    accessibilityIdentifier: "gram-composer-input",
                    capitalization: .sentences,
                    autocorrection: .default,
                    onCommandReturn: {
                        guard canSend else { return }
                        Task { await send() }
                    },
                    fixedHeight: editorHeight,
                    accentRanges: address.accent.map { [NSRange($0, in: draft)] } ?? [],
                    onSelectionChange: { offset, length in
                        let fromEnd = max(0, length - offset)
                        if fromEnd != draftCaretFromEnd { draftCaretFromEnd = fromEnd }
                    },
                    listKeys: mentionOpen ? mentionListKeys(matches) : nil,
                    placeCaretFromEnd: mentionCompletion.flatMap { draft == $0.text ? $0.caretFromEnd : nil }
                )
                .frame(minWidth: 0, maxWidth: .infinity)
            } accessory: {
                if !attachedFiles.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(attachedFiles) { file in
                                attachmentChip(file)
                                    .transition(AppMotion.chipTransition(reduceMotion: reduceMotion))
                            }
                        }
                        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: attachedFiles.map(\.id))
                        .padding(.horizontal, 7)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(AppMotion.opacityTransition)
                }
            } leading: {
                Button {
                    composerFocused = false
                } label: {
                    ComposerActionIcon(image: Image("ComposerKeyboard"))
                }
                .buttonStyle(ComposerIconButtonStyle())
                .accessibilityLabel("Collapse keyboard")
            } actions: {
                HStack(spacing: 4) {
                    ComposerAttachButton(busy: loadingPhoto) { showAttachSheet = true }
                        .disabled(sending || loadingPhoto)
                        .accessibilityIdentifier("gram-attach-button")
                    MicButton(
                        text: $draft,
                        isActive: isTabActive,
                        isHardwareCovered: isComposerCovered,
                        recording: $draftDictating,
                        context: isTabActive ? VoiceContext(knownTerms: roster.compactMap(\.name)) : .empty,
                        onVoiceSubmit: { _ in
                            guard canSend else { return }
                            Task { await send() }
                        }
                    )
                        .fixedSize()
                        .disabled(sending || loadingPhoto)
                    // One slot for Send and Saved Prompts, so the Send press survives the swap
                    // the clearing composer makes in the same frame.
                    ZStack {
                        if !hasDraftContent {
                            SavedPromptsMenu { prompt in
                                draft = prompt.text
                                Task { await send() }
                            }
                            .disabled(sending || loadingPhoto || draftDictating)
                            .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                            .accessibilityIdentifier("gram-saved-prompts")
                        } else {
                            Button {
                                Task { await send() }
                            } label: {
                                ComposerActionIcon(image: Image("ComposerSend"), primary: true, busy: sending,
                                                   progress: uploader.sendProgress(attachedFiles, sending: sending))
                            }
                            .buttonStyle(ComposerIconButtonStyle())
                            .disabled(!canSend)
                            .fixedSize()
                            .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                            .accessibilityLabel("Send gram")
                            .accessibilityIdentifier("gram-send-button")
                            .keyboardShortcut(.return, modifiers: .command)
                        }
                    }
                    .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: hasDraftContent)
                    .modifier(ChatSendPress(trigger: sendPresses))
                }
                .buttonStyle(.plain)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerCardHeight = $0 }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 8)
        }
        .background(Palette.ground)
        // The @-mention list floats 8 pt above the composer, over the feed, without moving it.
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if mentionOpen {
                    mentionList(matches)
                        .padding(.leading, 12)
                        .alignmentGuide(.top) { $0[.bottom] + 8 }
                        .transition(AppMotion.popoverTransition(reduceMotion: reduceMotion))
                }
            }
            .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: mentionOpen)
        }
        // A pick holds only while the draft's addressing mention still names that agent.
        .onChange(of: draft) { _, text in
            mentionHighlight.reset(to: mentionMatches)
            // The pick's own text keeps the list closed; the next edit is typing again.
            if text == mentionCompletion?.text {
                mentionListClosed = true
            } else {
                mentionCompletion = nil
                mentionListClosed = false
            }
            let address = draftAddress(for: text)
            attachmentRoute.observeDraftDestination(address.route, text: text)
            pickedAgent = address.retainedPickedAgent
        }
        // Typing keeps the caret's distance from the end, so a change of it is the caret moving
        // on its own: the list follows typing, and coming back to a mention already written
        // (to add a line after it) leaves Return to the text.
        .onChange(of: draftCaretFromEnd) { _, _ in mentionListClosed = true }
        // A Gram arriving can take the highlighted agent out of the list: it is forgotten.
        .onChange(of: matches.map(\.id)) { _, _ in mentionHighlight.keep(in: mentionMatches) }
    }

    /// The agent of the @-mention list a hardware keyboard's Up and Down have reached; Return
    /// picks it. The first agent again whenever the draft changes; a Gram that reorders the
    /// list keeps it on the same agent (GramMentionHighlight).
    @State private var mentionHighlight = GramMentionHighlight()
    /// Esc, a caret move or a pick closed the @-mention list; typing opens it again.
    @State private var mentionListClosed = false
    /// The last pick's text and where its caret goes (after the inserted name), while the
    /// draft is still that text.
    @State private var mentionCompletion: (text: String, caretFromEnd: Int)?

    /// An "@" is being typed at the caret and Esc has not closed the list: the list shows,
    /// with its agents or "No agents match".
    private var mentionQueryOpen: Bool {
        !mentionListClosed && GramMention.activeQuery(in: draft, cursor: draftCaret) != nil
    }

    private func mentionListKeys(_ agents: [GramRecipient]) -> ComposerTextField.ListKeys {
        // Each key reads the highlight and the list when it lands, not when the keys were
        // installed: Up or Down can move the highlight before the editor's next update, and
        // Return must pick the agent the list shows highlighted then.
        ComposerTextField.ListKeys(
            // "No agents match" has nothing to move to: the arrows stay the text view's.
            up: agents.isEmpty ? nil : { mentionHighlight.move(-1, in: mentionMatches) },
            down: agents.isEmpty ? nil : { mentionHighlight.move(1, in: mentionMatches) },
            // Return is the list's only while it picks someone, decided when Return lands:
            // with no highlighted agent (it left the list) it stays the text view's until Up
            // or Down chooses again.
            canPick: { mentionHighlight.pick(in: mentionMatches) != nil },
            pick: {
                if let agent = mentionHighlight.pick(in: mentionMatches) { pickMention(agent) }
            },
            close: { mentionListClosed = true }
        )
    }

    /// Mock D's list: "Send to one agent", the agents matching the "@" being typed (avatar,
    /// name, machine), and the reminder that no "@" means the shared queue.
    private func mentionList(_ agents: [GramRecipient]) -> some View {
        let shared = sharedNames
        let highlightedIndex = mentionHighlight.index(in: agents)
        return VStack(alignment: .leading, spacing: 0) {
            Text("Send to one agent")
                .font(Typography.app(12, .semibold))
                .foregroundStyle(Palette.textDim)
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 4)
            ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                let highlighted = index == highlightedIndex
                Button { pickMention(agent) } label: {
                    HStack(spacing: 12) {
                        GramAvatar(name: agent.from, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: agentTitle(agent, shared: shared))
                                .font(Typography.app(15, .semibold))
                                .foregroundStyle(Palette.text)
                            if let machine = agent.machine, !shared.contains(agent.name.lowercased()) {
                                Text(verbatim: machine)
                                    .font(Typography.app(13))
                                    .foregroundStyle(Palette.textDim)
                            }
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .background {
                        if highlighted {
                            RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
                                .fill(Palette.highlight)
                                .padding(.horizontal, 6)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(highlighted ? .isSelected : [])
                .accessibilityIdentifier("gram-mention-\(agentKey(agent, shared: shared))")
            }
            if agents.isEmpty {
                Text("No agents match")
                    .font(Typography.app(15))
                    .foregroundStyle(Palette.textDim)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                    .accessibilityIdentifier("gram-mention-empty")
            }
            Text("No @ and it goes to the shared queue.")
                .font(Typography.app(13))
                .foregroundStyle(Palette.textDim)
                .padding(.horizontal, 16)
                .padding(.top, 9)
                .padding(.bottom, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .top) { Rectangle().fill(Palette.hairline).frame(height: 1) }
                .padding(.top, 4)
        }
        .padding(.vertical, 6)
        .frame(width: 300)
        .background(RoundedRectangle(cornerRadius: 18).fill(Palette.surfaceRaised))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Palette.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gram-mention-list")
    }

    /// The bare names an "@" can address: the agents seen in Gram, once each. Two agents may
    /// share one; `draftAddress` tells them apart.
    private var mentionNames: [String] {
        GramMention.knownNames(for: gramAgents)
    }

    /// Bare names (lowercased) that more than one agent in Gram carries.
    private var sharedNames: Set<String> {
        var seen = Set<String>()
        var shared = Set<String>()
        for agent in gramAgents where !seen.insert(agent.name.lowercased()).inserted {
            shared.insert(agent.name.lowercased())
        }
        return shared
    }

    /// An agent's row title: its name, with its machine when another agent has the same name
    /// ("clientloop · hetzner-1").
    private func agentTitle(_ agent: GramRecipient, shared: Set<String>) -> String {
        guard shared.contains(agent.name.lowercased()) else { return agent.name }
        return "\(agent.name) · \(agent.machine ?? "this device")"
    }

    /// A row's identifier suffix: the bare name, or the full sender ID when the name is shared.
    private func agentKey(_ agent: GramRecipient, shared: Set<String>) -> String {
        shared.contains(agent.name.lowercased()) ? agent.from : agent.name
    }

    /// The field's caret in `draft`; nil (the end) when the offset is not a character boundary.
    private var draftCaret: String.Index? {
        let utf16 = draft.utf16
        let offset = min(utf16.count, max(0, utf16.count - draftCaretFromEnd))
        guard let index = utf16.index(utf16.startIndex, offsetBy: offset, limitedBy: utf16.endIndex)
        else { return nil }
        return index.samePosition(in: draft)
    }

    /// Every agent matching the "@" being typed at the caret, names starting with the query
    /// first; empty when no "@" is being typed there (or nothing matches).
    private var mentionMatches: [GramRecipient] {
        guard let active = GramMention.activeQuery(in: draft, cursor: draftCaret) else { return [] }
        let query = active.query.lowercased()
        guard !query.isEmpty else { return gramAgents }
        let starting = gramAgents.filter { $0.name.lowercased().hasPrefix(query) }
        let containing = gramAgents.filter {
            !$0.name.lowercased().hasPrefix(query) && $0.name.lowercased().contains(query)
        }
        return starting + containing
    }

    /// Replaces the name at the caret with the picked agent's "@name ", binds the mention to
    /// that exact agent, puts the caret after the inserted name and ends the completion.
    private func pickMention(_ agent: GramRecipient) {
        guard let active = GramMention.activeQuery(in: draft, cursor: draftCaret) else { return }
        let completed = GramMention.completion(draft, replacing: active.range, with: agent.name)
        mentionCompletion = completed
        // A pick ends the completion, also one that leaves the text as it was (the name was
        // already typed in full): Return and the arrows go back to the text.
        mentionListClosed = true
        draft = completed.text
        pickedAgent = agent
        attachmentRoute.invalidate()
    }

    /// Classifies where `text` goes and what it says using the shared `GramDraftAddress`
    /// classifier (single source of truth for composer hints, picker sync, route preservation,
    /// and Send).
    private func draftAddress(for text: String) -> GramDraftAddress {
        GramDraftAddress.classify(text, agents: gramAgents, pickedAgent: pickedAgent)
    }

    private var draftAddress: GramDraftAddress {
        draftAddress(for: draft)
    }

    /// Why the draft cannot be sent as it stands, if it cannot.
    private static func hint(for route: GramDraftRoute) -> String? {
        switch route {
        case .queue, .agent: return nil
        case .ambiguous(let name): return "Several agents are called \(name): pick one"
        case .unknown(let token):
            return token.isEmpty ? "Pick an agent after @" : "No agent called @\(token) in Gram"
        }
    }

    /// Explicit `@recipient` currently targeting the composer: the draft's own `@mention`
    /// when present, otherwise a recipient preserved from a partially-failed attachment batch.
    private func effectiveExplicitRecipient(for route: GramDraftRoute) -> String? {
        switch route {
        case .agent(let agent): return agent.from
        case .queue:
            guard !attachedFiles.isEmpty else { return nil }
            let replyToID = supportsGramReply ? replyingTo?.id : nil
            return attachmentRoute.preservedRecipient(forReplyTo: replyToID)
        case .ambiguous, .unknown: return nil
        }
    }

    /// Whether the draft goes to `agent` (by sender ID), or with nil to the shared queue.
    private func isAddressed(_ agent: GramRecipient?) -> Bool {
        switch draftAddress.route {
        case .queue:
            let replyToID = supportsGramReply ? replyingTo?.id : nil
            if !attachedFiles.isEmpty,
               let preservedTo = attachmentRoute.preservedRecipient(forReplyTo: replyToID) {
                return preservedTo == agent?.from
            }
            return agent == nil
        case .agent(let addressed): return addressed.from == agent?.from
        case .ambiguous, .unknown: return false
        }
    }

    /// The pill sheet's "Write to" an agent: that exact agent addresses the draft, as "@name "
    /// at the start in place of a leading mention (or a leading "@token" naming no one).
    private func address(_ agent: GramRecipient) {
        draft = GramMention.addressing(draft, to: agent.name, knownNames: mentionNames)
        pickedAgent = agent
        attachmentRoute.invalidate()
    }

    /// The pill sheet's "Shared queue": takes off every mention that would address the
    /// draft, wherever it is, and a leading "@token" naming no one.
    private func addressQueue() {
        draft = GramMention.unaddressed(draft, knownNames: mentionNames)
        pickedAgent = nil
        attachmentRoute.invalidate()
    }

    /// Something typed or attached: send takes the saved-prompts place.
    private var hasDraftContent: Bool {
        !attachedFiles.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        // Also blocked while a photo is loading, so tapping Send mid-load can't fire a
        // text-only message that races the attachment in behind it, and while dictating
        // (see MicButton): sending mid-dictation would clear the field, then the next
        // recognition partial would restore the just-sent text and re-enable a duplicate.
        guard !sending, !loadingPhoto, !draftDictating else { return false }
        let address = draftAddress
        switch address.route {
        case .queue, .agent: break
        case .ambiguous, .unknown: return false
        }
        // A bare "@vetrina" has no message: the body without the mention must say something.
        return !attachedFiles.isEmpty
            || !address.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if DEBUG
    /// For the UI tests: the `gram.post` calls the mock transport answered, one
    /// `to=<name|queue> text=<text>` per line (`MockTransport.gramPostLogSummary`), as the
    /// LABEL of `gram-post-calls` (the GuestPaneView probes' pattern). Not the value: on the
    /// iPhone tab an element with an empty value reads back the tab's badge ("3").
    /// Refreshed after each send. Beside it, `gram-opened-file`: "opened:<name>" once a file
    /// reached a viewer, "none" before; `gram-get-file-calls`: the mock's `gram.get_file`
    /// calls per id (`MockTransport.gramGetFileSummary`); `gram-list-pages`: how many older
    /// pages (`before_id` requests) the paged mock answered; and `gram-row-renders`
    /// (`GramRowRenderProbe`).
    private var postCallsProbeView: some View {
        ZStack {
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("gram-get-file-calls")
                .accessibilityLabel(getFileProbe.isEmpty ? "none" : getFileProbe)
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("gram-post-calls")
                .accessibilityLabel(postCallsProbe.isEmpty ? "none" : postCallsProbe)
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("gram-opened-file")
                .accessibilityLabel(openedFileProbe.isEmpty ? "none" : openedFileProbe)
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("gram-list-pages")
                .accessibilityLabel("\(listPagesProbe)")
            GramRowRenderProbe()
        }
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .task {
            guard ScreenshotMock.mode != nil else { return }
            while !Task.isCancelled {
                let summary = MockTransport.gramGetFileSummary
                if summary != getFileProbe { getFileProbe = summary }
                let pages = GramPagingMock.shared.pageRequests
                if pages != listPagesProbe { listPagesProbe = pages }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
    #endif

    private func attachmentChip(_ file: ComposerAttachment) -> some View {
        // A file still uploading can go: removing it cancels its upload. Only a send in
        // flight holds the strip, so the batch it is delivering stays whole.
        ComposerAttachmentChip(
            name: file.name, size: file.size, isImage: file.isImage,
            previewURL: file.staged?.url,
            state: attachmentState(file), canRemove: !sending,
            onRemove: { removeAttachment(file.id) },
            onRetry: { uploader.retry(file.id) }
        )
        .accessibilityIdentifier("gram-attachment")
    }

    private func attachmentState(_ file: ComposerAttachment) -> ComposerAttachmentState {
        .for(file, upload: uploader.phase(of: file.id), sending: sending,
             sendingID: sendingAttachmentID, failedID: failedAttachmentID)
    }

    private func removeAttachment(_ id: UUID) {
        guard let current = attachedFiles.first(where: { $0.id == id }) else { return }
        attachedFiles.removeAll { $0.id == id }
        if attachedFiles.isEmpty { attachmentRoute.invalidate() }
        // Cancels a running upload, deletes the staged bytes, and discards a finished upload.
        uploader.remove(current)
    }

    // MARK: - Reply helpers

    private func startReply(to message: GramMessage) {
        if replyingTo?.id != message.id {
            attachmentRoute.invalidateReply()
        }
        withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
            replyingTo = message
        }
        composerFocused = true
    }

    private func applyJumpPlan(_ plan: GramReplyJumpState.Plan) {
        if plan.clearsSearch {
            search = ""
            searchOpen = false
        }
        if plan.renderLimit > renderLimit {
            renderLimit = plan.renderLimit
        }
    }

    private func jumpToMessage(_ id: String) {
        jumpFetchTask?.cancel()
        jumpFetchTask = nil
        let allMessages = messages
        let visible = Self.filterMessages(allMessages, search: search)
        if let plan = replyJump.planJump(
            to: id,
            visibleMessageIDs: visible.map(\.id),
            allMessageIDs: allMessages.map(\.id),
            currentRenderLimit: renderLimit,
            activeSearch: search
        ) {
            applyJumpPlan(plan)
            return
        }
        // Otherwise, if older pages remain on the daemon, fetch up to a bounded number of
        // pages until the parent arrives, then scroll to it.
        guard inboxStore.inbox.nextCursor != nil else { return }
        jumpFetchTask = Task { @MainActor in
            defer { if !Task.isCancelled { jumpFetchTask = nil } }
            for _ in 0..<Self.searchPagesPerArrival {
                guard !Task.isCancelled, await loadMore() else { return }
                let loaded = messages
                let visibleLoaded = Self.filterMessages(loaded, search: search)
                if let plan = replyJump.planJump(
                    to: id,
                    visibleMessageIDs: visibleLoaded.map(\.id),
                    allMessageIDs: loaded.map(\.id),
                    currentRenderLimit: renderLimit,
                    activeSearch: search
                ) {
                    applyJumpPlan(plan)
                    return
                }
            }
        }
    }

    private func refreshCapabilities() async {
        let supported = (try? await client.knownCapabilities()?.gramReply) == true
        guard !Task.isCancelled else { return }
        if supportsGramReply != supported { supportsGramReply = supported }
    }

    private static let pendingNotificationPollNanos: UInt64 = 1_500_000_000

    private var hasPendingNotification: Bool {
        GramInbox.hasPendingNotification(in: messages)
    }

    private func wakePollForPendingNotification() {
        guard loadFailures == 0 else { return }
        pollWake.wakeIfSleepingLonger(than: Self.pendingNotificationPollNanos)
    }

    private static func replySnippet(for message: GramMessage) -> String {
        let collapsed = message.text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if !collapsed.isEmpty { return collapsed }
        return message.attachmentPreview ?? "Attachment"
    }

    /// Compact neutral banner above `AdaptiveComposer` showing which message the owner is
    /// replying to, its resolved target, and a cancel button. No coloured side stripe.
    private func replyBanner(for message: GramMessage, explicitRecipient: String?) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous)
        return HStack(spacing: DesignTokens.Space.stackMedium) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
                Text(verbatim: message.replyBannerTitle(explicitRecipient: explicitRecipient))
                    .font(Typography.app(12, .semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(1)
                Text(verbatim: Self.replySnippet(for: message))
                    .font(Typography.app(13))
                    .foregroundStyle(Palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                    replyingTo = nil
                    attachmentRoute.invalidateReply()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("Cancel reply")
            .accessibilityIdentifier("gram-reply-cancel")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gram-reply-banner")
    }

    /// Compact neutral banner shown when retrying remaining staged attachments after the first
    /// file cleared `@recipient` from `draft` (outside a reply). Lets the owner see and clear
    /// the preserved destination before retrying.
    private func preservedRecipientBanner(to recipient: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.selection, style: .continuous)
        let name = GramMessage.agentName(from: recipient)
        return HStack(spacing: DesignTokens.Space.stackMedium) {
            Image(systemName: "paperplane")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .accessibilityHidden(true)
            Text(verbatim: "Sending to @\(name)")
                .font(Typography.app(12, .semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                    attachmentRoute.clearPreservedRecipient()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverEffect(.highlight)
            .accessibilityLabel("Clear recipient")
            .accessibilityIdentifier("gram-preserved-recipient-cancel")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Palette.surface, in: shape)
        .overlay(shape.strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gram-preserved-recipient-banner")
    }

    /// Single-waiter wake signal for `pollLoop`, interrupting a long sleep when a newly posted
    /// message enters `notification.status == .pending` so the main loop switches immediately
    /// to its faster cadence without spawning a second polling task.
    @MainActor
    private final class PollWake {
        private var sleepTask: Task<Void, Never>?
        private var sleepToken: UInt64 = 0
        private var sleepNanos: UInt64 = 0
        private var woken = false

        func sleep(nanoseconds: UInt64) async -> Bool {
            sleepTask?.cancel()
            sleepToken &+= 1
            let token = sleepToken
            woken = false
            sleepNanos = nanoseconds
            let task = Task<Void, Never> {
                _ = try? await Task.sleep(nanoseconds: nanoseconds)
            }
            sleepTask = task
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            let wasWoken = sleepToken == token && woken
            if sleepToken == token {
                sleepTask = nil
                sleepNanos = 0
                woken = false
            }
            return wasWoken
        }

        func wakeIfSleepingLonger(than maxDuration: UInt64) {
            guard let sleepTask, sleepNanos > maxDuration else { return }
            woken = true
            sleepTask.cancel()
        }
    }

    // MARK: - Actions

    /// Load once, then poll while the page is visible so a new agent message appears
    /// without a manual refresh (the gram store has no event stream). Backs off when
    /// the server can't serve gram (a pre-deploy daemon), so a failing `gram.list`
    /// isn't hit every few seconds. Polls faster (~1.5 s) while any recent owner message
    /// has a `pending` notification so delivery settles promptly. Ends when the view goes
    /// away (task cancelled).
    ///
    /// The backoff is keyed on CONSECUTIVE FAILURES, not on `phase`. Keying it on
    /// `.unavailable` stopped working once the store outlived the page: both catch
    /// arms only escalate to `.unavailable` when there is nothing to show, so a
    /// remount against a daemon that has lost gram now has a warm cache, keeps
    /// `phase == .loaded`, and would retry every 6s forever over the SSH channel the
    /// terminal shares — for exactly the case the cache was added to serve.
    private func pollLoop() async {
        await load(initial: true)
        while !Task.isCancelled {
            // `.unavailable` implies a failure, so the counter alone covers both.
            let delay: UInt64 = if loadFailures > 0 {
                30_000_000_000
            } else if hasPendingNotification {
                Self.pendingNotificationPollNanos
            } else {
                6_000_000_000
            }
            let woken = await pollWake.sleep(nanoseconds: delay)
            if Task.isCancelled { break }
            // Interrupted out of a longer sleep because a newly-posted message entered
            // `pending`: loop immediately to sleep the shorter 1.5 s settle window.
            // Never skip `load()` when waking out of a failure backoff (`loadFailures > 0`).
            if woken && loadFailures == 0 && delay > Self.pendingNotificationPollNanos && hasPendingNotification {
                continue
            }
            await load(initial: false)
        }
    }

    /// A refresh the READER asked for: acknowledged, never dropped, and it reports the
    /// outcome truthfully.
    ///
    /// The plain `load(initial:)` was wired directly to the button, which made the
    /// control look dead in two ways. It returns early when a load is already running —
    /// and with a 6s ambient poll a tap often lands inside one — so the tap did nothing;
    /// and on an unchanged store it returns without altering a pixel, so a successful
    /// refresh was indistinguishable from a broken button.
    private func manualRefresh() async {
        readTracker.resetBackoff()
        if isLoading {
            // Run it after the in-flight load rather than discarding it, and say so now,
            // because the whole point is that a tap is never silently swallowed.
            refreshQueued = true
            acknowledge(.refreshing)
            return
        }
        // Progress replaces the previous result before the request goes out: an old "Up to
        // date" must not stand for a request the server has not answered yet.
        acknowledge(.refreshing)
        switch await load(initial: false) {
        case .unchanged: acknowledge(.upToDate)
        case .updated: acknowledge(.refreshed)
        case .failed(let message): acknowledge(.failed(message))
        }
    }

    /// A manual refresh's state, drawn by both the pill sheet's row and the banner.
    ///
    /// Progress and success are neutral plain text (`refreshStatusText`); a failure is a
    /// `FieldErrorLine`.
    private enum ManualRefreshState: Equatable {
        case idle
        case refreshing
        case upToDate
        case refreshed
        case failed(String)

        /// The neutral line for progress or success; nil when idle or failed.
        var statusText: String? {
            switch self {
            case .refreshing: return "Refreshing…"
            case .upToDate: return "Up to date"
            case .refreshed: return "Refreshed"
            case .idle, .failed: return nil
            }
        }

        /// The failure's message, drawn as a failure line; nil otherwise.
        var failure: String? {
            if case .failed(let message) = self { return message }
            return nil
        }

        /// What VoiceOver hears when this state is set; nil for idle.
        var announcement: String? { statusText ?? failure }
    }

    /// Set the manual refresh's state and speak it.
    ///
    /// The one place that speaks a manual result, failures included: the lines that show it
    /// may be covered (the banner under the pill sheet) or shown twice (sheet and banner), and
    /// a `FieldErrorLine` speaks on every appearance, so both failure lines are built with
    /// `announces: false` and each result is spoken exactly once. Setting the state it already
    /// has does nothing, so a queued request that then runs says "Refreshing…" once.
    ///
    /// A success expires after a few seconds; progress stays until its result, and a failure
    /// until the next refresh or a load that succeeds. Expiry is owned by a token so a later
    /// state cannot be cleared by an earlier one's timer.
    private func acknowledge(_ state: ManualRefreshState) {
        guard state != manualRefreshState else { return }
        manualRefreshState = state
        manualRefreshToken += 1
        if let text = state.announcement { AccessibilityNotification.Announcement(text).post() }
        guard state == .upToDate || state == .refreshed else { return }
        let token = manualRefreshToken
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if manualRefreshToken == token { manualRefreshState = .idle }
        }
    }

    /// What a load actually did, so a manual refresh can say something TRUE.
    ///
    /// Derived from the digest answer, not from a list-length delta. A delta is wrong in
    /// three real cases: at the refresh ceiling (a reader holding 500 gets the newest 500,
    /// so N arrivals push N out and the count does not move), against a concurrent
    /// server-side trim or delete (which offsets the delta to zero), and when the server
    /// first reflects the reader's own optimistic post (which would report "1 new message"
    /// about their own text).
    private enum LoadOutcome { case unchanged, updated, failed(String) }

    @discardableResult
    private func load(initial: Bool) async -> LoadOutcome {
        // One load at a time: overlapping loads would race each other.
        guard !isLoading else { return .unchanged }
        isLoading = true
        defer {
            isLoading = false
            // A tap that arrived mid-load is honoured now rather than lost.
            if refreshQueued {
                refreshQueued = false
                Task { await manualRefresh() }
            }
        }
        // A warm cache means there is something to render RIGHT NOW, so leave
        // `.loading` before touching the network.
        //
        // `phase` is `@State`, and on iPad this page is rebuilt inside the detail
        // column's `switch selectedTab` — the same destruction that motivated moving
        // the messages out of the view. So the phase resets to `.loading` on every
        // section switch, and merely declining to SET `.loading` (as this guard used
        // to) could not help: it was already `.loading` from the initialiser, and the
        // spinner rendered over a list that was already in hand. The cache saved the
        // bytes and none of the latency, which was the whole point.
        //
        // This also stops a failed refresh from spinning forever: both catch arms
        // below escalate to `.unavailable` only when there is nothing to show, and
        // otherwise leave `phase` alone — which, before this line, meant `.loading`
        // for good, with a "Showing the last loaded messages" banner above an empty
        // spinner and no Retry.
        // A cold start (slow-network fix 4): the first page this inbox showed last launch,
        // from disk, so there is something to render before the network answers. Its digest
        // comes with it, so the request below is conditional: an unchanged store answers in
        // a few hundred bytes and the kept page simply stays.
        if !inboxStore.inbox.hasLoaded, let kept = client.contentCache?.gramHead() {
            inboxStore.inbox.apply(kept)
            unread?.count = inboxStore.inbox.unreadCount
            showingCached = true
        }
        if inboxStore.inbox.hasLoaded, phase == .loading { phase = .loaded }
        if initial && !inboxStore.inbox.hasLoaded && messages.isEmpty { phase = .loading }
        do {
            // Conditional on the digest we hold. An unchanged store answers in a few
            // hundred bytes; only a real change ships the list.
            //
            // The limit COVERS WHAT IS LOADED, not just the first page. A changed answer
            // replaces the list (see GramInbox.apply — a head page says nothing about
            // what is older), so asking for one page would collapse a reader 200 rows
            // deep back to 40 every time a message arrived, and the sentinel would then
            // walk them down again one page at a time. Refreshing the whole window keeps
            // their place and still costs a fraction of the store; beyond the daemon's
            // own clamp there is nothing to gain by asking for more.
            // Reads confirmed while this request is out stay read (`GramInbox.apply`).
            let readStamp = inboxStore.inbox.readStamp
            let answer = try await client.gramList(
                ifUnchangedDigest: inboxStore.inbox.conditionalDigest,
                limit: min(max(Self.pageSize, inboxStore.inbox.messages.count),
                           Self.maxRefreshLimit),
                keepsForColdStart: true)
            // Capture pinned-at-bottom state and tip BEFORE `apply` mutates `messages` so a
            // burst of tall incoming rows cannot push `bottomID` off-screen and flip `atBottom`
            // to `false` before `onChange(of: feedTip)` runs.
            let previousTip = feedTip
            let wasPinnedAtBottom = feedVisibility.atBottom || feedVisibility.followingBottom
            let changed = inboxStore.inbox.apply(answer, readStamp: readStamp)
            // A saved copy whose file the store has since expired stops offering it.
            savedGrams.expireFiles(in: answer.messages ?? [])
            let recoveredFromFailure = loadFailures > 0
            let hadLoadedLive = hasLoadedLiveThisVisit
            hasLoadedLiveThisVisit = true
            phase = .loaded
            refreshNote = nil
            // A manual refresh's failure is over once a load succeeds, as `refreshNote` is.
            if manualRefreshState.failure != nil { manualRefreshState = .idle }
            showingCached = false
            loadFailures = 0
            if recoveredFromFailure { readTracker.resetBackoff() }
            if !supportsGramReply {
                Task { await refreshCapabilities() }
            }
            // Keep the tab badge in step with the store on every live load, including unchanged
            // replies (e.g. if an ambient poll on another tab wrote a stale count).
            unread?.count = inboxStore.inbox.unreadCount
            // Nothing moved: skip list reconciliation, but still sweep visible unread rows
            // so any earlier transient `gram.mark_read` failure retries now that SSH is up.
            guard changed || !answer.isUnchanged else {
                markVisibleUnreadIfNeeded()
                return .unchanged
            }
            // If the feed mounted on stale warm/cached 0-unread data before this first live
            // snapshot arrived with unread messages, re-run `WindowedBottomFeed`'s header-aware
            // open scroll so it lands on the first unread row instead of jumping past it.
            let willReopenUnread = !hadLoadedLive && inboxStore.inbox.unreadCount > 0 && unreadRule == nil
            if willReopenUnread {
                unreadRuleCaptured = false
                didInitialScroll = false
                suppressNextFeedTipScroll = true
                feedVisibility.followHold = nil
                reopenUnreadToken += 1
            } else if didInitialScroll, wasPinnedAtBottom, search.isEmpty,
                      let updatedTip = feedTip,
                      GramReadTracker.isNewerTip(
                          oldID: previousTip?.id,
                          oldUnixMs: previousTip?.createdUnixMs,
                          newID: updatedTip.id,
                          newUnixMs: updatedTip.createdUnixMs
                      ) {
                requestFollowBottom()
            }
            // Drop optimistic posts the server now reflects; unconfirmed ones stay
            // visible via `messages` (gram.post writes synchronously, so any in-flight
            // load started BEFORE a post can no longer discard it).
            let serverIDs = Set(inboxStore.inbox.messages.map(\.id))
            pendingPosts.removeAll { serverIDs.contains($0.id) }
            // Retire delete-tombstones the server has confirmed gone; keep only those
            // it still returns (a poll that raced the delete), which stay suppressed.
            deletedIDs.formIntersection(serverIDs)
            markVisibleUnreadIfNeeded()
            schedulePostLayoutReadSweep()
            return .updated
        } catch is CancellationError {
            return .unchanged
        } catch let error as APIError where error.code == "gram_unavailable" {
            loadFailures += 1
            showingCached = false   // the banner below says what is shown now
            let note = "Gram is unavailable right now."
            if messages.isEmpty {
                phase = .unavailable("Gram isn't available on this server yet.")
            } else {
                refreshNote = note
            }
            return .failed(note)
        } catch {
            if Task.isCancelled { return .unchanged }
            // A daemon predating the gram build answers an unknown-method error, NOT
            // `gram_unavailable`, so a first-load failure gets one honest message
            // covering both "not deployed yet" and "couldn't reach it", plus a Retry.
            loadFailures += 1
            showingCached = false
            if messages.isEmpty {
                phase = .unavailable(
                    "Gram isn't available on this server yet, or the messages couldn't load.")
                return .failed("Refresh failed.")
            }
            let note = "Refresh failed. Showing the last loaded messages."
            refreshNote = note
            return .failed(note)
        }
    }

    /// How many messages one page carries.
    ///
    /// 40 fills more than a screen on every idiom, so the reader never sees the
    /// sentinel do its work on the first draw, and it is small enough that the open
    /// costs a few tens of KB instead of the ~900 KB the whole store weighs. Older
    /// pages are the same size: a scroll that keeps going should keep costing the same.
    static let pageSize = 40

    /// Ceiling for the head refresh, matching the daemon's own `GRAM_LIST_MAX_LIMIT`.
    /// A reader who has paged past it keeps scrolling through the sentinel; the refresh
    /// simply stops growing.
    static let maxRefreshLimit = 500

    /// Ask for the page older than everything loaded. Driven by the sentinel at the end
    /// of the list, so it runs exactly when the reader reaches the bottom.
    ///
    /// Its own in-flight flag, NOT `isLoading`: the 6-second head poll and a page fetch
    /// answer different questions, and sharing one flag would make each starve the
    /// other precisely while the reader is scrolling. Both WAIT for each other rather
    /// than bailing: bailing left the sentinel spinning with nothing to re-trigger it.
    ///
    /// The inbox's `generation` is read BEFORE the request and handed back with the
    /// answer, so a page built on a cursor that a head replacement has since invalidated
    /// is dropped instead of landing below rows the new head no longer contains. A drop
    /// is then RETRIED here, because the cursor may not have moved — an in-place row
    /// change (a queue item being grabbed) counts as a change — and the sentinel's task
    /// is keyed on the cursor, so nothing else would re-fire.
    ///
    /// Returns whether the loaded list actually grew, so a search looping over older pages
    /// (`loadOlderMatches`) can tell a page that landed from a stuck one.
    @discardableResult
    private func loadMore() async -> Bool {
        await waitWhile { isLoadingPage }
        guard !isLoadingPage else { return false }
        isLoadingPage = true
        defer { isLoadingPage = false }
        for _ in 0..<2 {
            await waitWhile { isLoading }
            guard let cursor = inboxStore.inbox.nextCursor else { return false }
            let generation = inboxStore.inbox.generation
            do {
                let answer = try await client.gramList(limit: Self.pageSize, beforeID: cursor)
                if inboxStore.inbox.appendPage(answer, generation: generation) {
                    savedGrams.expireFiles(in: answer.messages ?? [])
                    pageError = nil
                    return true
                }
                // Refused as stale, or an answer of ids already held. Retry once against
                // the current generation; a second miss ends the attempt without a note,
                // since nothing failed — the list simply did not grow.
                guard inboxStore.inbox.generation != generation else { return false }
            } catch {
                // A cancelled fetch is not a failure: the reader changed or cleared the
                // search (which cancels its fetch) or left. Reporting it would flash an
                // error for every keystroke.
                guard !Task.isCancelled else { return false }
                // Surfaced ON the sentinel, not in `refreshNote`: a successful head poll
                // clears that note within six seconds and the reader would be left with a
                // spinner, no message and no way to retry.
                pageError = "Couldn't load older messages."
                return false
            }
        }
        return false
    }

    /// Up to two seconds of yielding while `condition` holds. Two seconds because that
    /// is the scale of one gram round trip on the shared SSH channel; past that the
    /// caller reports rather than waits.
    private func waitWhile(_ condition: () -> Bool) async {
        for _ in 0..<20 where condition() {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// How many older pages one arrival at the top of a search's results may fetch looking
    /// for a match. The daemon has no search, so search covers the loaded messages; this
    /// bounds what reaching the top costs when the next match is far back.
    static let searchPagesPerArrival = 5

    /// During a search: fetch older pages until one adds a match, at most
    /// `searchPagesPerArrival` of them, then stop. Run by the sentinel's arrival
    /// (`loadOlderPage`) and by the "No matches in recent messages" button
    /// (`searchOlderMessages`). Returns whether a match was added.
    ///
    /// Overlap is serialised by `loadMore`, which waits for the page in flight and appends
    /// under a generation check. A search change cancels the task running this
    /// (`FeedVisibility.olderFetch`), so it stops at the next page boundary and leaves
    /// `searchingOlder` to the new query.
    private func loadOlderMatches() async -> Bool {
        let query = search
        let before = visibleMessages.count
        searchingOlder = true
        defer { if !Task.isCancelled { searchingOlder = false } }
        for _ in 0..<Self.searchPagesPerArrival {
            guard !Task.isCancelled, search == query, await loadMore() else { return false }
            if visibleMessages.count > before {
                searchedOlderWithoutMatch = nil
                return true
            }
        }
        if !Task.isCancelled, search == query { searchedOlderWithoutMatch = messages.count }
        return false
    }

    /// The "No matches in recent messages" button: the same bounded search of older pages.
    /// The feed is not on screen, so this owns the fetch itself; a match brings the feed
    /// back, which opens at the newest match.
    private func searchOlderMessages() {
        guard !searchingOlder else { return }
        pageError = nil
        feedVisibility.olderFetch?.cancel()
        feedVisibility.olderFetch = Task { @MainActor in
            guard await loadOlderMatches(), !Task.isCancelled else { return }
            renderLimit = max(renderLimit, visibleMessages.count)
        }
    }


    private func send() async {
        let address = draftAddress
        let text = address.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachedFiles
        let replyToID = supportsGramReply ? replyingTo?.id : nil
        // Capture the destination BEFORE any await. Otherwise the draft's "@name" could
        // change mid-upload and a file (possibly a secret) would post to a different agent
        // than the one addressed when Send was tapped. The field is also disabled while
        // sending, but capturing is the real guarantee. A draft that names no agent, or
        // names several, is never sent (to the shared queue or anywhere).
        let to: String?
        switch address.route {
        case .queue: to = nil
        case .agent(let agent): to = agent.from
        case .ambiguous, .unknown: return
        }
        // A file with no caption is fine; an empty text-only message is not.
        guard (!text.isEmpty || !files.isEmpty), !sending else { return }
        if ChatSendMotion.acceptSend(reduceMotion: reduceMotion) { sendPresses += 1 }
        sending = true
        // Drop the keyboard the moment the message is committed, so the composer
        // stops covering the tab bar (the field has no Return-to-send to resign it).
        composerFocused = false
        defer {
            sending = false
            sendingAttachmentID = nil
            #if DEBUG
            postCallsProbe = MockTransport.gramPostLogSummary
            #endif
        }
        sendError = nil
        failedAttachmentID = nil

        // Text-only: snapshot the draft, destination, and reply parent at tap time just
        // like attachment sends. Any owner edit while the post is in flight invalidates
        // the batch so completion never clobbers the edited draft or active reply.
        guard !files.isEmpty else {
            let batch = attachmentRoute.beginSend(
                explicitDraftTo: to,
                replyTo: replyToID,
                text: draft,
                preservePending: false
            )
            do {
                let posted = try await client.gramPost(text: text, to: to, replyTo: replyToID)
                let clearedDraft = attachmentRoute.consumeDraftForSend(batch: batch, currentDraft: draft)
                if clearedDraft { draft = "" }
                let shouldConsumeReply = attachmentRoute.finishSend(
                    batch: batch,
                    succeeded: true,
                    hasRemainingAttachments: false,
                    clearedDraft: clearedDraft,
                    text: draft
                )
                if shouldConsumeReply, replyingTo?.id == batch.route.replyTo {
                    replyingTo = nil
                }
                pendingPosts.removeAll { $0.id == posted.id }
                pendingPosts.insert(posted, at: 0)
                if posted.notification?.isPending == true {
                    wakePollForPendingNotification()
                }
            } catch {
                attachmentRoute.finishSend(
                    batch: batch,
                    succeeded: false,
                    hasRemainingAttachments: false,
                    clearedDraft: false,
                    text: draft
                )
                sendError = (error as? APIError).map { Self.postErrorText($0.message, to: to) }
                    ?? "Couldn't send. Try again."
            }
            return
        }

        // One post per file (the wire is one-file-per-message), through the shared
        // `GramAttachmentSender`. Each file has been uploading since it was added
        // (`uploader`): the ones that landed post at once, the rest are awaited. The text
        // rides as the FIRST file's caption; the rest post with no text. `draft` is
        // cleared the instant that first message posts, so a retry of the remaining files
        // never re-sends the caption onto a different file, while `GramAttachmentRouteState`
        // preserves the selected `@recipient` across retries unless the owner cancels or
        // mutates the route while the send is in flight. Every attachment uses default server
        // notifications (`notify: nil`) so out-of-order uploads never drop the caption or
        // file references from the agent's prompt.
        let batch = attachmentRoute.beginSend(
            explicitDraftTo: to,
            replyTo: replyToID,
            text: draft
        )
        let captionID = files.first?.id
        let sender = uploader.sender(client: client, into: $attachedFiles, post: { file, attachment in
            let isCaption = file.id == captionID
            let posted = try await client.gramPost(
                text: isCaption ? text : "",
                to: batch.route.to,
                attachment: attachment,
                replyTo: batch.route.replyTo
            )
            // Optimistic: kept in `pendingPosts`, so a concurrent poll's snapshot
            // cannot drop it; de-duped by id, reconciled once the server reflects it.
            pendingPosts.removeAll { $0.id == posted.id }
            pendingPosts.insert(posted, at: 0)
            if isCaption, attachmentRoute.consumeDraftForSend(batch: batch, currentDraft: draft) {
                draft = ""
            }
            if posted.notification?.isPending == true {
                wakePollForPendingNotification()
            }
            return posted.id
        })
        let result = await sender.send(files, sending: { sendingAttachmentID = $0.id }) { file in
            guard let index = attachedFiles.firstIndex(where: { $0.id == file.id }) else { return }
            attachedFiles[index] = file
        }
        // Keep only the not-yet-sent files staged, so a failure leaves the rest ready
        // for a one-tap retry (the failed file keeps its upload id, so the retry posts
        // the bytes already uploaded); a full success clears the strip. Already-sent
        // messages are live and are not rolled back.
        let posted = Set(attachedFiles.filter { $0.messageID != nil }.map(\.id))
        let captionPosted = captionID.map { posted.contains($0) } ?? false
        attachedFiles.removeAll { posted.contains($0.id) }
        // Each post consumed its upload: nothing left on the host to discard.
        uploader.forget(posted)
        let succeeded: Bool
        if case .success = result {
            succeeded = true
        } else {
            succeeded = false
        }
        let shouldConsumeReply = attachmentRoute.finishSend(
            batch: batch,
            succeeded: succeeded,
            hasRemainingAttachments: !attachedFiles.isEmpty,
            clearedDraft: captionPosted,
            text: draft
        )
        if shouldConsumeReply, replyingTo?.id == batch.route.replyTo {
            replyingTo = nil
        }
        if case .failure(let failure) = result {
            failedAttachmentID = failure.attachment.id
            let reason: String
            if let error = failure.error as? APIError {
                // A post still refused after the sender's retries means the daemon has
                // not reaped the upload connection at all. The bytes are staged and
                // complete, so this is a retry rather than a failure — but the raw
                // daemon sentence ("read the upload connection to EOF") would be
                // meaningless to the owner.
                reason = error.code == "upload_in_progress"
                    ? "Still finishing the last upload. Tap Send again."
                    : Self.postErrorText(error.message, to: batch.route.to)
            } else {
                reason = "Couldn't send. Try again."
            }
            sendError = failure.note(reason)
        }
    }

    /// The daemon refuses a `to` it cannot deliver to with "no live agent named '…'; omit
    /// --to …" (herdr gram.post). The list offers every reachable agent, but a peer the Gram
    /// relay does not allow, or an agent that just stopped, still lands here: say so plainly
    /// rather than echo the CLI's hint. Anything else is shown as the daemon put it.
    static func postErrorText(_ message: String, to: String?) -> String {
        guard let to, message.hasPrefix("no live agent named") else { return message }
        let name = GramMessage.agentName(from: to)
        return to.contains("/")
            ? "Couldn't send to \(name): its machine isn't reachable for Gram from here (check the Gram relay settings)."
            : "Couldn't send to \(name): it's no longer running."
    }

    /// Open a message's file, downloading it only the FIRST time.
    ///
    /// A gram message is immutable, so its id names one set of bytes forever. Before
    /// this, every open re-fetched them over SSH — the page's cleanup deleted the temp
    /// file on dismissal, so reopening a large attachment made the reader wait through
    /// the whole transfer again for a file the device had already received. A cache hit
    /// now presents immediately and touches the network not at all.
    ///
    /// `expectedBytes` comes from the ROW, not from a lookup: the Saved tab is local
    /// and outlives the server copy, so resolving a size through the inbox returned nil
    /// for exactly the rows the saved bar was added for. Each caller passes the size it
    /// already renders.
    private func openFile(id: String, expectedBytes: Int? = nil) {
        guard downloadingFileFor == nil else { return }

        // CACHE HIT: no task, no spinner, no request. Presented synchronously so the
        // reader sees the file on the same frame as the tap.
        //
        // The bytes are read ONLY when a viewer needs them. QuickLook takes the cached
        // file by URL, so reading it here would pull a whole video into memory on the
        // main actor and then discard it — the exact case this feature exists to make
        // fast. Markdown and web documents do need the bytes, and the routing decision
        // needs only the name and the stored mime.
        if let hit = Downloads.cached(id: id) {
            if GramPreviewRouter.needsBytes(name: hit.name, mime: hit.mime) {
                guard let data = try? Data(contentsOf: hit.url, options: .mappedIfSafe) else {
                    sendError = "Couldn't open the file."
                    return
                }
                present(data: data, name: hit.name, mime: hit.mime, cachedAt: hit.url)
            } else {
                // nil bytes: QuickLook opens the cached file itself.
                present(data: nil, name: hit.name, mime: hit.mime, cachedAt: hit.url)
            }
            return
        }

        // The download is the connection's, not this page's (#574): it runs on through a
        // switch to Agents and lands in the cache; the page only waits on it.
        guard downloads.start(
            id: id,
            purpose: .open,
            expectedBytes: expectedBytes,
            transfer: Downloads.transfer(id, client: client)
        ) else { return }
        followHeldDownload()
    }

    /// Waits on the reader's open or save and finishes it here when it lands: presents the
    /// file, or hands it to the export picker. Run when the reader starts one and again each
    /// time the page comes on screen, so a download started before a switch to Agents has
    /// its ring back and opens when it lands (#574). Going off screen ends the WAIT, never
    /// the download: one that lands while the reader is away is simply in the cache, and
    /// the next tap opens it at once; one that failed meanwhile is reported on return.
    private func followHeldDownload() {
        if let failure = downloads.takeFailure() {
            reportDownloadFailure(failure.error, purpose: failure.purpose)
        }
        guard let held = downloads.held else { return }
        heldWait?.cancel()
        let wait = downloads.join(id: held.id)
        // Captured before the wait: a disconnect that wipes the cache meanwhile bumps it,
        // and the export below must not write the payload back to disk after sign-out.
        let epoch = Downloads.currentEpoch
        heldWait = Task {
            do {
                // Reserve before scheduling this task: even an immediate cache fill
                // must deliver the requested open/save to the active page.
                guard let fetched = try await wait() else { return }
                // The page went off screen as it landed: present nothing over another tab.
                if Task.isCancelled { return }
                switch held.purpose {
                case .open:
                    if fetched.data.isEmpty, let cached = fetched.cached {
                        if GramPreviewRouter.needsBytes(name: fetched.name, mime: fetched.mime) {
                            let data = try await Task.detached(priority: .userInitiated) {
                                try Data(contentsOf: cached.url, options: .mappedIfSafe)
                            }.value
                            if Task.isCancelled { return }
                            present(data: data, name: fetched.name, mime: fetched.mime, cachedAt: cached.url)
                        } else {
                            present(data: nil, name: fetched.name, mime: fetched.mime, cachedAt: cached.url)
                        }
                    } else {
                        present(data: fetched.data, name: fetched.name, mime: fetched.mime, cachedAt: fetched.cached?.url)
                    }
                case .save:
                    if fetched.data.isEmpty, let cached = fetched.cached {
                        try stageExport(name: fetched.name, from: cached.url, epoch: epoch)
                    } else {
                        try stageExport(name: fetched.name, data: fetched.data, epoch: epoch)
                    }
                }
            } catch is CancellationError {
                // The page went off screen, or the download was cancelled: nothing to report.
            } catch {
                reportDownloadFailure(error, purpose: held.purpose)
            }
        }
    }

    private static let downloadLog = Logger(subsystem: "herdrup", category: "gram-download")

    private func reportDownloadFailure(_ error: Error, purpose: GramDownloadStore.Purpose) {
        let verb = purpose == .open ? "open" : "save"
        Self.downloadLog.error("gram file \(verb, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        sendError = GramDownloadStore.failureMessage(for: error, purpose: purpose)
    }

    /// Show already-held bytes in the right viewer (`GramPreviewRouter`). Shared by the
    /// cache-hit and post-download paths so both render a markdown or web document
    /// identically. `cachedAt` is the cache entry for the ORIGINAL bytes when one exists.
    @MainActor
    private func present(data: Data?, name: String, mime: String = "", cachedAt: URL? = nil) {
        #if DEBUG
        openedFileProbe = "opened:\(name)"
        #endif
        do {
            preview = try GramPreviewRouter.preview(data: data, name: name, mime: mime, cachedAt: cachedAt)
        } catch {
            sendError = "Couldn't open the file."
        }
    }

    /// Download a file and hand it to the system document-export picker, which saves it
    /// to a real, user-chosen location (Finder ~/Documents / ~/Downloads on Mac, Files
    /// on iOS). Unlike QuickLook's "Save to Files", this does not land in the hidden
    /// app-sandbox container on Mac, so the saved file is where the owner expects it.
    private func saveFile(id: String, expectedBytes: Int? = nil) {
        guard downloadingFileFor == nil else { return }

        // Already downloaded once: export from the cache rather than fetching the same
        // bytes again. The picker needs its own copy under the file's real name, so the
        // cached file is COPIED into a per-export dir — the export must not hand the
        // picker a file that eviction can delete underneath it.
        if let hit = Downloads.cached(id: id) {
            do {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let fileURL = dir.appendingPathComponent(hit.name)
                try FileManager.default.copyItem(at: hit.url, to: fileURL)
                exportFile = ExportFile(url: fileURL, dir: dir)
                return
            } catch {
                // Fall through to a fresh download rather than failing the save.
            }
        }

        // The connection's download, as an open's (#574); `followHeldDownload` exports it.
        guard downloads.start(
            id: id,
            purpose: .save,
            expectedBytes: expectedBytes,
            transfer: Downloads.transfer(id, client: client)
        ) else { return }
        followHeldDownload()
    }

    /// Hands downloaded bytes to the export picker under the file's real name.
    private func stageExport(name: String, data: Data, epoch: Int) throws {
        // The SAME window the epoch exists for applies to the export copy: the bytes can
        // land after disconnect() wiped the cache but before the wait is cancelled. Writing
        // the export dir then would leave the whole payload on disk after sign-out — the
        // cache guard alone does not cover it.
        guard Downloads.currentEpoch == epoch else { return }
        // A per-export temp dir so the file keeps its real name (the picker uses the
        // file's own name) without colliding with the preview temp file.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(GramStaging.safeFileName(name))
        try data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        exportFile = ExportFile(url: fileURL, dir: dir)
    }

    private func stageExport(name: String, from sourceURL: URL, epoch: Int) throws {
        guard Downloads.currentEpoch == epoch else { return }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(GramStaging.safeFileName(name))
        try FileManager.default.copyItem(at: sourceURL, to: fileURL)
        exportFile = ExportFile(url: fileURL, dir: dir)
    }

    /// The reader's cancel of their own open or save (the message's menu): the transfer
    /// ends, and the next open starts afresh.
    private func cancelDownload(id: String) {
        downloads.cancel(id: id)
    }

    /// Fetch an image attachment into the download cache so its card shows the picture
    /// before the owner opens it; the card decodes it from there (`GramRow.loadThumbnail`).
    /// Called by the card while it is on screen, and cancelled with it.
    ///
    /// The rules (`GramImagePreview`): images only, none over the size cap (those keep the
    /// placeholder until opened), at most two at once. It never takes `downloadingFileFor`,
    /// so an open or save of any file is never refused or delayed by it, and an open of
    /// this image while it runs adopts its transfer (`GramDownloadStore`) rather than starting one.
    private func prefetchImage(_ message: GramMessage) async {
        guard let file = message.file, GramImagePreview.shouldPrefetch(file),
              await Self.cachedOffMain(message.id) == nil
        else { return }
        do {
            try await prefetchSlots.acquire()
        } catch {
            return   // scrolled away while queued
        }
        defer { prefetchSlots.release() }
        // An open may have cached it while this waited for a slot.
        guard await Self.cachedOffMain(message.id) == nil else { return }
        // A failure leaves the placeholder; a tap still opens normally.
        _ = try? await downloads.fetch(
            id: message.id,
            expectedBytes: Self.expectedFileBytes(for: file.size),
            transfer: Downloads.transfer(message.id, client: client)
        )
    }

    /// `Downloads.cached` reads the file's metadata from disk: off the main thread on paths
    /// that run while the reader scrolls.
    nonisolated static func cachedOffMain(_ id: String) async -> CachedGramFile? {
        await Task.detached(priority: .userInitiated) { Downloads.cached(id: id) }.value
    }

    /// The file's expected size in bytes for download progress, or nil when unknown.
    private static func expectedFileBytes(for size: UInt64) -> Int? {
        guard size > 0 else { return nil }
        return Int(clamping: size)
    }

    /// Downloaded gram files, kept so a second open does not re-fetch over SSH.
    ///
    /// In CACHES, not `temporaryDirectory`, and that distinction is the feature: the
    /// page's cleanup unlinks temp files on dismissal, which is exactly why reopening a
    /// file downloaded it again. Caches survives the page, is excluded from backup by
    /// the system, and may be purged under storage pressure — a purge costs one
    /// re-download, never correctness.
    ///
    /// The work is `HerdrKit.GramFileCache`'s, not this file's, for the same reason
    /// staging is: this target cannot run on CI, and a cache that never hits is
    /// invisible — the open still works, it is merely slow again.
    enum Downloads {
        static let root: URL = {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return base.appendingPathComponent("gram-downloads", isDirectory: true)
        }()

        /// Sibling staging directory on the same filesystem as `root` so moving a streamed
        /// download into `GramFileCache` is an instant rename and `GramFileCache.evict`
        /// never touches in-flight files. Each launch writes into its own subdirectory so
        /// `sweepAbandonedStagingOffMainActor` can reclaim orphaned `.part` files left by a
        /// force quit or jetsam kill without racing with active downloads.
        static let stagingRoot: URL = {
            root.deletingLastPathComponent().appendingPathComponent("gram-downloads-tmp", isDirectory: true)
        }()

        private static let stagingSession: URL = {
            stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        }()

        static func makeStagingURL() -> URL {
            stagingSession.appendingPathComponent(UUID().uuidString, isDirectory: false)
        }

        /// Remove streamed download staging left by previous app sessions (a crash, force
        /// quit, or jetsam kill runs no `defer` cleanup). Called once at app launch off
        /// the main actor alongside `ComposerStaging.sweepAbandonedOffMainActor()`.
        static func sweepAbandonedStagingOffMainActor() async {
            let root = stagingRoot
            let current = stagingSession.lastPathComponent
            await Task.detached(priority: .utility) {
                GramStaging.sweepAbandoned(root: root, keeping: current)
            }.value
        }

        /// Streams a Gram attachment to disk and moves it into `GramFileCache`. Shared by
        /// GramView, ChatToolFiles, ChatAttachments, and ChatImageViewer so every download
        /// for an id goes through one implementation and one `GramDownloadStore` transfer.
        /// Captures only `client` and value parameters so the transfer outlives any view.
        static func transfer(
            _ id: String,
            client: HerdrClient,
            expectedSize: UInt64? = nil,
            maxBytes: Int = HerdrClient.gramMaxFileBytes,
            isGuest: Bool = false
        ) -> GramDownloadStore.Transfer {
            return { report in
                let epoch = Self.currentEpoch
                let tempURL = Self.makeStagingURL()
                defer { try? FileManager.default.removeItem(at: tempURL) }
                let (name, mime, size) = try await client.gramDownloadFile(
                    id: id,
                    to: tempURL,
                    expectedSize: expectedSize,
                    maxBytes: maxBytes,
                    isGuest: isGuest,
                    onProgress: { received, total in report(received, total > 0 ? total : nil) }
                )
                // Cancelled (the reader's cancel, the session's end, or the last prefetch
                // scrolled away): stop before moving any file into the cache, so a late
                // completion can't strand one.
                try Task.checkCancellation()
                // Move the streamed temp file into the cache off the main actor. `store`
                // checks the epoch before and after.
                let cached = await Task.detached(priority: .userInitiated) {
                    Self.store(movingFile: tempURL, id: id, name: name, mime: mime, epoch: epoch)
                }.value
                if let cached {
                    return (name, mime, Data(), cached)
                }
                guard Self.currentEpoch == epoch else {
                    throw CancellationError()
                }
                if size == 0 {
                    return (name, mime, Data(), nil)
                }
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: tempURL, options: .mappedIfSafe)
                }.value
                return (name, mime, data, nil)
            }
        }

        static func cached(id: String) -> CachedGramFile? {
            GramFileCache.cached(id: id, in: root)
        }

        /// Session epoch. Sign-out bumps it BEFORE wiping, and a store carrying a stale
        /// epoch is refused — see `invalidate()` for why that is needed.
        private static let lock = NSLock()
        private static var epoch = 0

        static var currentEpoch: Int { lock.withLock { epoch } }

        /// Store a streamed file on disk during `epoch` by moving it into the cache without
        /// reading its bytes into memory. Refused when the session has ended since, and
        /// re-checked AFTER the write, because `disconnect()` can wipe the root while this
        /// is mid-flight and a late write would otherwise leave an attachment on disk after
        /// sign-out.
        @discardableResult
        static func store(
            movingFile source: URL, id: String, name: String, mime: String, epoch storeEpoch: Int
        ) -> CachedGramFile? {
            guard currentEpoch == storeEpoch else {
                try? FileManager.default.removeItem(at: source)
                return nil
            }
            let stored = GramFileCache.store(movingFile: source, id: id, name: name, mime: mime, in: root)
            guard currentEpoch == storeEpoch else {
                GramFileCache.remove(id: id, in: root)
                try? FileManager.default.removeItem(at: source)
                return nil
            }
            return stored
        }

        /// Keep a file this device just posted, under its message id, by moving its staged
        /// copy in: an open from Chat's attachment list or Gram is then a cache hit and
        /// never downloads the bytes this device uploaded. Off the main actor, with the
        /// same epoch rule as `store`.
        static func keep(_ file: ComposerAttachment) async {
            let epoch = currentEpoch
            await Task.detached(priority: .utility) {
                guard currentEpoch == epoch, let id = file.messageID else { return }
                GramFileCache.keep(file, in: root)
                if currentEpoch != epoch { GramFileCache.remove(id: id, in: root) }
            }.value
        }

        static func remove(id: String) {
            GramFileCache.remove(id: id, in: root)
            GramThumbnails.remove(id: id)
            ChatAttachmentThumbnailCache.remove(for: id)
        }

        /// Sign-out and account removal: downloaded bytes must not survive the account
        /// that could read them.
        ///
        /// The epoch is bumped FIRST. `disconnect()` then cancels the connection's
        /// downloads (`GramDownloadStore.cancelAll`), but cancellation is cooperative: a
        /// download whose bytes have already landed can still reach `store` after the
        /// wipe. Bumping first makes that store a no-op, and `store` re-checks afterwards
        /// so a write that slipped through is removed again.
        static func invalidate() {
            lock.withLock { epoch += 1 }
            GramFileCache.removeAll(in: root)
            try? FileManager.default.removeItem(at: stagingRoot)
            GramThumbnails.removeAll()
            ChatReplyImageStore.invalidate()
            ChatAttachmentThumbnailCache.removeAll()
            GitmootMessageCache.shared.removeAll()
        }

        /// Whether `url` is a cache entry, so the page's temp-file cleanup leaves it
        /// alone. Standardized first, so a `/private/var` vs `/var` difference cannot
        /// make a cached file look temporary and get unlinked.
        ///
        /// Compared by PATH COMPONENTS, not by string prefix: `hasPrefix` on the raw
        /// path also accepts a sibling directory like `gram-downloads-old`, which would
        /// exempt files that are not ours from cleanup and leave them on disk.
        static func isCached(_ url: URL) -> Bool {
            let rootParts = root.standardizedFileURL.pathComponents
            let urlParts = url.standardizedFileURL.pathComponents
            guard urlParts.count > rootParts.count else { return false }
            return Array(urlParts.prefix(rootParts.count)) == rootParts
        }
    }

    /// Delete a message (and its file bytes) after the server confirms — so a
    /// failed delete leaves the row in place rather than lying that it's gone.
    private func delete(_ message: GramMessage) {
        Task {
            do {
                try await client.gramDelete(id: message.id)
                // Tombstone it so an in-flight poll (snapshot predating the delete)
                // can't briefly resurrect the row; cleared in `load` once the server
                // no longer returns it.
                deletedIDs.insert(message.id)
                inboxStore.inbox.remove(id: message.id)
                pendingPosts.removeAll { $0.id == message.id }
                if replyingTo?.id == message.id {
                    replyingTo = nil
                    attachmentRoute.invalidate()
                }
                // The downloaded copy must not outlive the message it came from: a
                // deleted gram's attachment stays readable on disk otherwise.
                Downloads.remove(id: message.id)
            } catch let error as APIError {
                sendError = "Couldn't delete: \(error.message)"
            } catch {
                sendError = "Couldn't delete. Try again."
            }
        }
    }

    /// Loads older pages until the window holds every unread message, so the inbox opens at
    /// the first unread one even when it is older than the first page: the daemon's unread
    /// count covers the whole store, while `captureUnreadRule` can only see loaded messages.
    /// Stops when nothing is missing (`GramInbox.isMissingUnread`), on cancellation, or when
    /// a page does not grow the list.
    private func loadUnreadIntoWindow() async {
        guard search.isEmpty else { return }
        while !Task.isCancelled, inboxStore.inbox.isMissingUnread {
            guard await loadMore() else { return }
        }
    }

    /// Anchors the "N unread" rule on the oldest unread message, BEFORE anything is marked
    /// read, so reading does not move or erase it under the reader. No unread clears it.
    private func captureUnreadRule() {
        unreadRuleCaptured = true
        let unread = messages.filter(\.isUnread)
        unreadRule = unread.last.map { UnreadRule(messageID: $0.id, count: unread.count) }
    }

    /// Where the inbox opens: the first unread message, the row the "N unread" rule sits on,
    /// so the reader starts where the unread messages begin; nil (the newest message) when
    /// nothing is unread. Read on open, right after `captureUnreadRule`. Only while that
    /// message is still unread, so a feed shown again later in the same visit (Saved and
    /// back, a search's "No matches" and back) after the reader has read it opens at the
    /// newest, and only while it is shown (a search may filter it out).
    private func unreadOpenTarget() -> String? {
        guard let id = unreadRule?.messageID,
              visibleMessages.contains(where: { $0.id == id && $0.isUnread }) else { return nil }
        return id
    }

    /// Widens the drawn window to the first unread message when it is older than the window,
    /// so the feed has its row to open at.
    private func drawUnreadOpenTarget() {
        guard let id = unreadOpenTarget(),
              let index = visibleMessages.firstIndex(where: { $0.id == id }),
              index >= renderLimit else { return }
        renderLimit = index + 1
    }

    /// The feed has landed where it opens (`WindowedBottomFeed` saw its bottom marker come on
    /// screen, or the first unread row reach the top, after the scroll was issued): from now
    /// on rows that appear are being read. The rows already on screen are read one turn
    /// later, once this layout pass's appear/disappear callbacks have dropped the top rows
    /// the first layout built.
    private func feedLanded() {
        // Only clear once the unread reopen has captured its rule (or none is pending), so a
        // finishing initial bottom-scroll task cannot clear the guard before `onChange(of: feedTip)`.
        if unreadRuleCaptured || reopenUnreadToken == 0 {
            suppressNextFeedTipScroll = false
        }
        Task { @MainActor in
            markVisibleUnreadIfNeeded()
            // A feed that fits shows the top too.
            if feedVisibility.sentinelOnScreen { requestOlderPage() }
        }
    }

    /// Sweeps currently on-screen unread rows through `readTracker`, retrying any whose
    /// earlier `gram.mark_read` failed transiently once their cooldown has elapsed (or after
    /// `resetBackoff()`). Only runs once the feed has landed and Saved is not showing.
    private func markVisibleUnreadIfNeeded() {
        guard GramReadTracker.canAutoMarkRead(
            didInitialScroll: didInitialScroll,
            isTabActive: isTabActive,
            mountsChat: scenePhase.mountsChat,
            showingSaved: showingSaved
        ) else { return }
        for message in readTracker.dueForMarkRead(visibleIDs: feedVisibility.rows, messages: messages) {
            markReadIfNeeded(message)
        }
        scheduleReadRetryIfNeeded()
    }

    /// Schedules a single cancellable retry after the shortest remaining failure cooldown
    /// among currently visible unread rows, so transient `gram.mark_read` failures recover
    /// automatically even when `pollLoop` is backed off or idle.
    private func scheduleReadRetryIfNeeded() {
        readRetryTask?.cancel()
        readRetryTask = nil
        guard GramReadTracker.canAutoMarkRead(
            didInitialScroll: didInitialScroll,
            isTabActive: isTabActive,
            mountsChat: scenePhase.mountsChat,
            showingSaved: showingSaved
        ) else { return }
        guard let delay = readTracker.nextRetryDelay(visibleIDs: feedVisibility.rows, messages: messages) else {
            return
        }
        let nanos = UInt64(max(0.05, delay) * 1_000_000_000)
        readRetryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            readRetryTask = nil
            markVisibleUnreadIfNeeded()
        }
    }

    /// Arms `WindowedBottomFeed`'s bounded bottom-follow settle task so newly arriving rows
    /// while pinned at the bottom stay scrolled into view and mark read without a scroll event.
    private func requestFollowBottom() {
        trimWindowIfAtBottom()
        followBottomToken += 1
        feedVisibility.followHold = followBottomToken
        schedulePostLayoutReadSweep()
    }

    /// Sweeps visible unread rows once SwiftUI finishes laying out newly inserted or scrolled
    /// rows and updating `feedVisibility.rows`.
    private func schedulePostLayoutReadSweep() {
        postLayoutReadSweepTask?.cancel()
        postLayoutReadSweepTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            postLayoutReadSweepTask = nil
            markVisibleUnreadIfNeeded()
        }
    }

    private func cancelReadTasks() {
        readRetryTask?.cancel()
        readRetryTask = nil
        postLayoutReadSweepTask?.cancel()
        postLayoutReadSweepTask = nil
    }

    /// The sentinel's automatic fetch: ONE older page per arrival of the sentinel on screen
    /// (see `FeedVisibility.pageArmed`), never before the initial scroll, and not over a
    /// failure (that waits for the reader's tap on the sentinel). During a search, one
    /// bounded search of older pages per arrival instead (`loadOlderMatches`). Held in
    /// `FeedVisibility.olderFetch`, so a new or cleared search cancels it.
    private func requestOlderPage() {
        guard didInitialScroll, feedVisibility.pageArmed, !feedVisibility.anchoring,
              !feedVisibility.pageRequested, pageError == nil else { return }
        feedVisibility.pageArmed = false
        feedVisibility.pageRequested = true
        feedVisibility.olderFetch = Task { @MainActor in
            let grew = await loadOlderPage()
            // Cancelled by a search change, which has already reset the flags for the new query.
            guard !Task.isCancelled else { return }
            feedVisibility.pageRequested = false
            // Nothing landed, so no anchor scroll will re-arm: the next arrival may fetch.
            if !grew { feedVisibility.pageArmed = true }
        }
    }

    /// One older window: loaded messages above the drawn window first (no fetch), else the
    /// next page from the daemon, drawn whole; during a search, older pages until one adds
    /// a match (`loadOlderMatches`). Then the previously-top message is scrolled back to the
    /// top so the reader keeps their place (see `pageAnchorID`). Returns whether the feed grew.
    private func loadOlderPage() async -> Bool {
        let top = feedEntries.first?.id
        if hasHiddenOlder {
            // A reveal from a task the next keystroke already cancelled must not move the
            // window or anchor the new query's feed.
            guard !Task.isCancelled else { return false }
            renderLimit += Self.renderWindow
        } else {
            let grew: Bool
            if search.isEmpty {
                grew = await loadMore()
            } else {
                grew = await loadOlderMatches()
            }
            // Cancelled: the search changed while the page was in flight, and the new
            // query's feed must not be scrolled to the old one's anchor.
            guard grew, !Task.isCancelled else { return false }
            renderLimit = max(renderLimit, visibleMessages.count)
        }
        if let top { pageAnchorID = top }
        return true
    }

    /// Slides the drawn window back to `renderWindow` once it grows past
    /// `GramFeedWindow.followedCap` while following the bottom (mirroring
    /// `ChatView.slideWindowToTail`). Animations disabled so removing off-screen rows above
    /// the viewport does not jump what the reader sees.
    private func trimWindowIfAtBottom(feed: ScrollViewProxy? = nil) {
        guard didInitialScroll, replyJump.pendingTargetID == nil, !replyJumpInFlight else { return }
        let next = GramFeedWindow.trimmedLimit(
            current: renderLimit,
            window: Self.renderWindow,
            atBottom: feedVisibility.atBottom,
            isSearching: !search.isEmpty
        )
        guard next != renderLimit else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { renderLimit = next }
        if let feed {
            Task { @MainActor in feed.scrollTo(Self.feedBottomID, anchor: .bottom) }
        }
    }

    /// Resets an expanded window back to `renderWindow` when Gram goes off-screen
    /// (backgrounded or inactive tab) so remounting never rebuilds hundreds of eager rows.
    private func trimWindowForOffscreen() {
        let next = GramFeedWindow.backgroundLimit(
            current: renderLimit,
            window: Self.renderWindow,
            isSearching: !search.isEmpty
        )
        guard next != renderLimit else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { renderLimit = next }
    }

    /// Opens or folds one "Read more" segment of a message.
    private func setExpanded(_ id: String, segment: Int, _ open: Bool) {
        if open {
            expandedTexts[id, default: []].insert(segment)
        } else {
            expandedTexts[id]?.remove(segment)
            if expandedTexts[id]?.isEmpty == true { expandedTexts[id] = nil }
        }
    }

    private func markReadIfNeeded(_ message: GramMessage) {
        guard GramReadTracker.canAutoMarkRead(
            didInitialScroll: true,
            isTabActive: isTabActive,
            mountsChat: scenePhase.mountsChat,
            showingSaved: showingSaved
        ) else { return }
        if !unreadRuleCaptured { captureUnreadRule() }
        // Skip if already read, currently in flight, or inside its transient-failure cooldown.
        guard message.isUnread, readTracker.begin(message.id) else { return }
        let id = message.id
        Task {
            do {
                try await client.gramMarkRead(id: id)
                readTracker.succeeded(id)
                // Flip the local copy only after the server confirms — an unread
                // agent->owner message always lives in the server snapshot.
                inboxStore.inbox.markRead(id: id)
                // Reading a message clears it from the badge immediately.
                unread?.count = inboxStore.inbox.unreadCount
            } catch {
                // Record failure cooldown and schedule a single cancellable retry once the
                // cooldown elapses, so transient wake/reconnect failures recover automatically
                // even when `pollLoop` is backed off.
                readTracker.failed(id)
                scheduleReadRetryIfNeeded()
            }
        }
    }

    /// Marks EVERY unread message read, ignoring any active search — the button says "Read all"
    /// and the badge must reach zero, so marking only the filtered matches would leave a
    /// non-zero badge with no visible cause. Serial, not a TaskGroup: this sends one id per
    /// `gram.mark_read` (current herdr also takes an `ids` list, but an older daemon takes
    /// only `id`), so a serial loop is both the existing idiom and the one that cannot
    /// flood a forwarded SSH connection.
    private func markAllRead() async {
        guard !markingAllRead else { return }
        markingAllRead = true
        defer { markingAllRead = false }
        markAllNote = nil
        // Snapshot the ids first: `serverMessages` is mutated inside the loop and a poll may
        // replace it mid-pass, so iterating the live array could skip or repeat a message.
        //
        // The ids come from an unread-ONLY fetch, not from the loaded window. The inbox
        // is paged, so the window holds the newest messages and an older unread one
        // would otherwise be left unread while the badge — counted by the daemon over
        // the whole store — kept showing it. That fetch is small by construction; on a
        // daemon that cannot page it returns the same ids the window would have given.
        var pending: [String]
        do {
            let unreadAnswer = try await client.gramList(unreadOnly: true)
            pending = (unreadAnswer.messages ?? []).filter(\.isUnread).map(\.id)
        } catch {
            pending = serverMessages.filter { $0.isUnread }.map(\.id)
        }
        // Ids this pass actually marked, re-applied after the loop: `load` REPLACES
        // `serverMessages` wholesale, so a poll landing mid-pass reverts the flips written
        // below and the badge would still show a count after a fully successful pass.
        var marked: Set<String> = []
        var attempted = 0
        var failed = 0
        // Two passes: an id a row's own `onAppear` had in flight when we first reached it is
        // retried once, by which time that Task has cleared its entry — otherwise "Read all"
        // could silently leave it unread if that Task's own call failed (its catch is a no-op).
        for _ in 0..<2 {
            var stillInFlight: [String] = []
            for id in pending {
                // Someone else's pass already read it; nothing left to do for this id.
                // An id absent from the window is NOT skipped: it came from the
                // unread-only fetch, so it is unread and simply older than the page.
                if let loaded = serverMessages.first(where: { $0.id == id }), !loaded.isUnread {
                    continue
                }
                // Reusing the existing in-flight set via `beginForced` is the sole claim
                // operation and stops a duplicate `gram.mark_read`.
                guard readTracker.beginForced(id) else { stillInFlight.append(id); continue }
                attempted += 1
                do {
                    try await client.gramMarkRead(id: id)
                    readTracker.succeeded(id)
                    marked.insert(id)
                    inboxStore.inbox.markRead(id: id)
                } catch {
                    readTracker.failed(id)
                    failed += 1
                }
            }
            pending = stillInFlight
            if pending.isEmpty { break }
        }
        // Whatever array is current now, the ids we confirmed read are read. Ids still in flight
        // elsewhere are left to their own Task, which flips them on success.
        for id in marked { inboxStore.inbox.markRead(id: id) }
        unread?.count = inboxStore.inbox.unreadCount
        // Partial failure is reported, not swallowed: the badge will still show a count and the
        // reader needs to know why. Its OWN slot, not `refreshNote` — the 6-second poll clears
        // that one unconditionally on success, so the explanation would outlive the badge by
        // seconds at most. `sendError` carries the same reasoning (see its declaration).
        markAllNote = failed == 0 ? nil : "\(failed) of \(attempted) could not be marked read."
    }
}

/// A Gram file staged for export, plus the temp dir holding it (removed once the
/// export picker finishes copying it to the chosen location).
private struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
    let dir: URL
}

/// Wraps `UIDocumentPickerViewController(forExporting:asCopy:)` so a downloaded Gram
/// file saves to a real, user-chosen location — the Finder save panel (real
/// ~/Documents / ~/Downloads) on Mac, the Files picker on iPhone/iPad. QuickLook's
/// built-in "Save to Files" maps "Documents" to the hidden app-sandbox container on
/// the Designed-for-iPad Mac build, which is why saved files seem to disappear.
private struct FileExportPicker: UIViewControllerRepresentable {
    let url: URL
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onFinish() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onFinish() }
    }
}

/// The Saved section's feed, read like the inbox: oldest at the top and the newest at the
/// bottom, on the inbox's `WindowedBottomFeed`. It draws only the newest
/// `GramView.renderWindow` saved messages, and reaching the top reveals the next older
/// window, putting the previously-top message back at the top so the reader keeps their
/// place. Saved is local and complete, so a reveal never fetches, and there is no read
/// tracking or composer resize to follow. A search filters `saved` before it gets here and
/// starts over from the newest window.
private struct GramSavedFeed: View {
    /// The saved messages to show, newest first (the store's order), after the search filter.
    let saved: [SavedGram]
    let search: String
    /// The floating header's bottom edge (`GramView.headerBottom`): rows under it are not on
    /// screen, and an anchored row may land at it.
    let headerBottom: CGFloat
    /// `GramView.newestToken`: a re-tap of the selected Gram tab goes to the newest saved.
    let newestToken: Int
    /// Whether the hosting Gram tab is active on screen.
    let isTabActive: Bool
    let downloadingFileFor: String?
    let downloadBytes: (received: Int, total: Int)?
    let onOpenFile: (SavedGram) -> Void
    let onSaveFile: (SavedGram) -> Void
    let onCancelDownload: (SavedGram) -> Void
    let onUnsave: (SavedGram) -> Void

    @Environment(\.scenePhase) private var scenePhase

    /// How many of the newest saved messages are drawn. Grows by a window per arrival at the
    /// top; a new search starts it over.
    @State private var renderLimit = GramView.renderWindow
    /// The previously-top message after a reveal; the feed scrolls back to it.
    @State private var anchorID: String?
    /// Bumped each time the feed comes on screen, so its trackers report again (see
    /// `WindowedBottomFeed.appearance`).
    @State private var appearance = 0
    @State private var visibility = FeedVisibility()
    /// The feed has landed on the newest saved message (the first layout starts at the top, and
    /// the sentinel it builds there was never seen). In `visibility`, not `@State`: nothing
    /// drawn depends on it, and re-rendering this feed when it lands left the reveal's anchor
    /// short of the top on iPad (the previously-top row stayed low, the oldest in view).
    private var landed: Binding<Bool> {
        Binding(get: { visibility.landed }, set: { visibility.landed = $0 })
    }

    private var hasHiddenOlder: Bool { saved.count > renderLimit }
    /// The drawn window, oldest at the top.
    private var drawn: [SavedGram] { Array(saved.prefix(renderLimit).reversed()) }

    var body: some View {
        let rows = drawn
        ScrollViewReader { feed in
            WindowedBottomFeed(
                feed: feed,
                items: rows,
                spacing: 14,
                showsSentinel: hasHiddenOlder,
                bottomID: "gram-saved-bottom",
                feedID: "gram-saved-feed",
                // How many saved messages are drawn, so a UI test can tell the window from all.
                messagesID: "gram-saved-messages",
                messagesValue: "\(rows.count) of \(saved.count) saved",
                column: .conversation(probe: "gram-column"),
                visibleTop: headerBottom,
                search: search,
                visibility: visibility,
                appearance: $appearance,
                landed: landed,
                anchorID: $anchorID,
                newestRequest: newestToken,
                // A feed that fits shows the top too.
                onLanded: { if visibility.sentinelOnScreen { revealOlder() } },
                onSentinelArrival: revealOlder,
                onBottomReached: { trimWindowIfAtBottom(feed: feed) },
                isMounted: isTabActive,
                sentinel: {
                    HStack(spacing: 8) {
                        Spinner()
                        Text("Loading older saved messages…")
                    }
                    .font(Typography.app(12))
                    .foregroundStyle(Palette.textFaint)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("gram-saved-older")
                },
                row: { _, s in
                    SavedGramRow(
                        saved: s,
                        isDownloadingFile: downloadingFileFor == s.id,
                        downloadProgress: downloadingFileFor == s.id ? downloadBytes : nil,
                        onOpenFile: { onOpenFile(s) },
                        onSaveFile: { onSaveFile(s) },
                        onCancelDownload: { onCancelDownload(s) },
                        onUnsave: { onUnsave(s) }
                    )
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("gram-saved-\(s.id)")
                },
                footer: { EmptyView() }
            )
            .onChange(of: search) { _, _ in renderLimit = GramView.renderWindow }
            .onChange(of: scenePhase) { _, phase in
                if !phase.mountsChat { trimWindowForOffscreen() }
            }
            .onChange(of: isTabActive) { _, active in
                if !active { trimWindowForOffscreen() }
            }
        }
    }

    /// Slides an expanded Saved window back to `GramView.renderWindow` once the reader
    /// returns to the bottom (mirroring `GramView.trimWindowIfAtBottom`).
    private func trimWindowIfAtBottom(feed: ScrollViewProxy) {
        guard visibility.landed else { return }
        let next = GramFeedWindow.trimmedLimit(
            current: renderLimit,
            window: GramView.renderWindow,
            atBottom: visibility.atBottom,
            isSearching: !search.isEmpty
        )
        guard next != renderLimit else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { renderLimit = next }
        Task { @MainActor in feed.scrollTo("gram-saved-bottom", anchor: .bottom) }
    }

    /// Resets an expanded Saved window when going off-screen (background or inactive tab).
    private func trimWindowForOffscreen() {
        let next = GramFeedWindow.backgroundLimit(
            current: renderLimit,
            window: GramView.renderWindow,
            isSearching: !search.isEmpty
        )
        guard next != renderLimit else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { renderLimit = next }
    }

    /// One older window per arrival of the sentinel, after the feed has landed. The message on
    /// top now is put back at the top once the window is drawn above it.
    private func revealOlder() {
        guard visibility.landed, visibility.pageArmed, !visibility.anchoring, hasHiddenOlder else { return }
        visibility.pageArmed = false
        let top = drawn.first?.id
        renderLimit += GramView.renderWindow
        if let top { anchorID = top }
    }
}

#if DEBUG
/// For the UI tests: how many times a `GramRow` body has run, so a test can hold the feed to
/// a render budget (`gram-row-renders`).
@MainActor
enum GramRowRenders {
    private(set) static var count = 0
    static func record() { count += 1 }
    /// A UI test reusing the app (UITestReset): no row drawn yet.
    static func reset() { count = 0 }

    /// PROBE ONLY (#1496): calls of `GramRow.==` since the page last drew. Main thread only.
    nonisolated(unsafe) static var compared = 0
    static func takeCompared() -> Int { defer { compared = 0 }; return compared }

    /// PROBE ONLY (#1496): stdout goes to a file, so `_printChanges` can be read by the test.
    static let trace: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gram-redraw.log")
        freopen(url.path, "w", stdout)
        setvbuf(stdout, nil, _IOLBF, 0)
        return url
    }()
    static var traceTail: String {
        let text = (try? String(contentsOf: trace, encoding: .utf8)) ?? "no trace"
        return String(text.suffix(9000))
    }
}

/// PROBE ONLY (#1496), arm B: every row keeps the closures it was first given, so nothing in it
/// changes between keystrokes. (They go stale; the probe never uses them.)
@MainActor
final class GramStableRows {
    static let on = UITestConfig.environment["HERDR_PROBE_STABLE"] == "1"
    private var first: [String: GramRow] = [:]

    func adopt(_ row: GramRow) -> GramRow {
        guard Self.on else { return row }
        let key = "\(row.message.id) \(row.onReply == nil) \(row.onTapReplyPreview == nil)"
        guard let kept = first[key] else {
            first[key] = row
            return row
        }
        var row = row
        row.onOpenFile = kept.onOpenFile
        row.onSaveFile = kept.onSaveFile
        row.onCancelDownload = kept.onCancelDownload
        row.onPrefetchImage = kept.onPrefetchImage
        row.onToggleSave = kept.onToggleSave
        row.onDelete = kept.onDelete
        row.onSetExpanded = kept.onSetExpanded
        row.onReply = kept.onReply
        row.onTapReplyPreview = kept.onTapReplyPreview
        return row
    }
}

/// The `gram-row-renders` probe: `GramRowRenders.count` as its label, polled. Its own view and
/// state, so the poll re-renders this probe alone, never the page whose rows it counts.
private struct GramRowRenderProbe: View {
    @State private var count = 0
    @State private var why = ""

    var body: some View {
        Color.clear
            .accessibilityElement()
            .accessibilityIdentifier("gram-row-renders")
            .accessibilityValue(why)
            .accessibilityLabel("\(count)")
            .task {
                guard ScreenshotMock.mode != nil else { return }
                while !Task.isCancelled {
                    if GramRowRenders.count != count {
                        count = GramRowRenders.count
                    }
                    let trace = GramRowRenders.traceTail
                    if trace != why { why = trace }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
    }
}
#endif

/// One feed row with what draws around it: a time separator, the unread rule, and whether it
/// opens or closes a sender group. Shared by the owner's inbox and a guest's Gram tab.
struct GramFeedEntry: Identifiable {
    let message: GramMessage
    /// The time separator above the row, when the gap from the previous one is over an
    /// hour or the day changed (and above the first row).
    let separator: Date?
    /// The unread rule above the row.
    let unreadCount: Int?
    let startsGroup: Bool
    let endsGroup: Bool
    var id: String { message.id }
    var startsAfterMarker: Bool { separator != nil || unreadCount != nil }

    /// `rows` (oldest first) with their separators, the unread rule above `unreadRule`'s
    /// message, and their sender groups. A separator or the rule breaks a group.
    static func entries(oldestFirst rows: [GramMessage],
                        unreadRule: (messageID: String, count: Int)? = nil,
                        runKeys: [String]? = nil) -> [GramFeedEntry] {
        let calendar = Calendar.current
        let markers: [(separator: Date?, unread: Int?)] = rows.indices.map { index in
            let date = rows[index].createdAt
            let separates = index == 0
                || date.timeIntervalSince(rows[index - 1].createdAt) > 3600
                || !calendar.isDate(date, inSameDayAs: rows[index - 1].createdAt)
            let unread = unreadRule?.messageID == rows[index].id ? unreadRule?.count : nil
            return (separates ? date : nil, unread)
        }
        func breaks(_ index: Int) -> Bool { markers[index].separator != nil || markers[index].unread != nil }
        // `runKeys`, one per row: who the row belongs to beyond its names (the guest's
        // combined Gram passes each row's grant, so two shares' same-named agents never
        // form one sender run, herdrup#732).
        func sameRun(_ a: Int, _ b: Int) -> Bool {
            GramRow.sameRun(rows[a], rows[b]) && (runKeys.map { $0[a] == $0[b] } ?? true)
        }
        return rows.indices.map { index in
            let next = index + 1
            return GramFeedEntry(
                message: rows[index],
                separator: markers[index].separator,
                unreadCount: markers[index].unread,
                startsGroup: index == 0 || breaks(index) || !sameRun(index - 1, index),
                endsGroup: next == rows.count || breaks(next) || !sameRun(index, next)
            )
        }
    }
}

/// One feed row with what draws above it (its time separator and the unread rule) and the
/// feed's gaps: 2 pt inside a sender group, 10 pt between groups.
struct GramFeedRow<Row: View>: View {
    let index: Int
    let entry: GramFeedEntry
    @ViewBuilder let row: () -> Row

    var body: some View {
        VStack(spacing: 0) {
            if let date = entry.separator {
                GramTimeSeparator(date: date)
                    .padding(.top, index == 0 ? 0 : 16)
            }
            if let count = entry.unreadCount {
                GramUnreadRule(count: count)
                    .padding(.top, index == 0 && entry.separator == nil ? 0 : 12)
            }
            row()
                .padding(.top, index == 0 && !entry.startsAfterMarker ? 0 : (entry.startsGroup ? 10 : 2))
        }
    }
}

/// One message in the feed: option D's iMessage layout in herdr's colours (round 3).
///
/// An agent's group opens with a "name · machine" line and carries the sender's avatar
/// beside its last bubble; the owner's own posts sit on the right with a status line
/// ("Grabbed by …" / "Delivered to …"). Prose folds past four lines, fenced code draws in a
/// monospaced inset with Copy, an image attachment shows as a picture card and any other
/// file as a file card, sharing one card with the text when the message has both. A file
/// the store expired draws as a file card with nothing to open (`GramExpiredFileCard`).
///
/// `viewer` says whose feed it is: the owner's inbox, or a guest's Gram of the agents
/// shared with them (`GuestGramConversation`), which draws the same rows with less to do.
struct GramRow: View, Equatable {
    /// Who reads the feed, and so what a row offers.
    enum Viewer: Equatable {
        /// The owner's inbox: every action, image previews, the owner's file downloads.
        case owner
        /// A guest: Copy only (no Save, Delete or Save to Files); every file draws as a card,
        /// opened by the guest's bounded piece-by-piece download (`gram.get_file_chunk`),
        /// never from the owner's download cache; the cards carry the guest identifiers.
        case guest
    }

    let message: GramMessage
    var isDownloadingFile: Bool
    /// Reply bytes received against bytes expected for THIS row's download, when the
    /// transport reports them. nil means no measurement — the card's ring spins rather
    /// than showing a share that is not driven by anything.
    var downloadProgress: (received: Int, total: Int)?
    /// The feed has landed where it opens: before that its first layout passes
    /// through rows the reader never sees, so an image card must not fetch for them.
    var feedLanded: Bool
    /// The floating header's bottom edge in `GramView.feedPageSpace` (0 until measured): an
    /// image card under the header is not on screen.
    var visibleTop: CGFloat = 0
    /// The feed's appearance count (`GramView.feedAppearance`), so an image card still on
    /// screen when the tab comes back reports again.
    var appearance = 0
    var isSaved: Bool
    /// The text segments of THIS message the reader opened with "Read more" (by segment
    /// index). Owned by the page, so a rebuilt row does not fold the text again.
    var expandedSegments: Set<Int> = []
    /// The UI text-size setting. Not drawn from directly (`Typography.scale` is a global),
    /// but compared in `==`: without it a size change would leave every row at the old size.
    var fontScale: Double = 1
    var onOpenFile: () -> Void
    var onSaveFile: () -> Void
    /// Ends the reader's own open or save of this file (`GramDownloadStore.cancel`): it
    /// outlives the page now, so leaving no longer stops it (#574). The owner's only.
    var onCancelDownload: () -> Void = {}
    /// Fetches the image attachment into the download cache without opening it (see
    /// `GramView.prefetchImage`); returns when it is cached, refused or failed.
    var onPrefetchImage: () async -> Void
    var onToggleSave: () -> Void
    var onDelete: () -> Void
    /// Opens (true) or folds (false) a text segment, by index.
    var onSetExpanded: (Int, Bool) -> Void
    /// Answers this message from the menu, hover button, or swipe-to-reply: the owner's
    /// Gram wires it when `capabilities.gram_reply` is true; the guest's combined Gram
    /// (#697) addresses the composer to the message's agent. Nil offers no Reply.
    var onReply: (() -> Void)?
    /// Resolved quoted-reply preview (server `replyPreview` or fallback from loaded messages).
    var resolvedReplyPreview: GramReplyPreview? = nil
    /// Briefly highlighted after jumping to this row from a quoted reply preview.
    var isReplyHighlighted = false
    /// Invoked when the reader taps the quoted reply preview inside this row.
    var onTapReplyPreview: ((String) -> Void)? = nil
    /// Shared swipe-to-reply controller for owner inbox rows; nil disables swipe-to-reply.
    var replySwipeController: GramReplySwipeController? = nil
    /// The first message of a sender group: draws the sender line.
    var startsGroup = true
    /// The last message of a group: draws the avatar and the bubble tail.
    var endsGroup = true
    /// This device's own machine label, for a local sender's "name · machine" line (a
    /// federated sender carries its own). Empty when unknown: the line shows the name only.
    var localMachine = ""
    var viewer: Viewer = .owner

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The image attachment's picture, decoded once its bytes are in the download cache.
    @State private var thumbnail: UIImage?
    /// The image card is inside the feed's visible bounds (its own placement report, see
    /// `imageCard`). Row state, not page state: see there.
    @State private var onScreen = false
    /// Pointer hover over this row (iPadOS trackpad / Mac), revealing the inline Reply icon.
    @State private var isHovered = false

    /// The card is on screen and the feed has landed: only then does it fetch a preview it
    /// does not have.
    private var isOnScreen: Bool { feedLanded && onScreen }

    /// Everything the row draws from, closures excluded (they only act). The feed applies
    /// `.equatable()`, so a page render (a composer keystroke, a poll, another file's
    /// download progress) skips every row whose inputs are unchanged. An input missing here
    /// is drawn stale, so every new drawing input belongs in this list. The feed's landing,
    /// header edge and appearance matter to an image card only, so a text row ignores them.
    nonisolated static func == (lhs: GramRow, rhs: GramRow) -> Bool {
        GramRowRenders.compared += 1
        let same = sameInputs(lhs, rhs)
        if !same {
            var diff: [String] = []
            if lhs.message != rhs.message { diff.append("message \(lhs.message.id)>\(rhs.message.id)") }
            if lhs.isDownloadingFile != rhs.isDownloadingFile { diff.append("downloading") }
            if lhs.isSaved != rhs.isSaved { diff.append("saved") }
            if lhs.expandedSegments != rhs.expandedSegments { diff.append("expanded") }
            if lhs.fontScale != rhs.fontScale { diff.append("font \(lhs.fontScale)>\(rhs.fontScale)") }
            if lhs.startsGroup != rhs.startsGroup || lhs.endsGroup != rhs.endsGroup { diff.append("group") }
            if lhs.localMachine != rhs.localMachine { diff.append("machine") }
            if lhs.resolvedReplyPreview != rhs.resolvedReplyPreview { diff.append("reply preview") }
            if lhs.isReplyHighlighted != rhs.isReplyHighlighted { diff.append("highlight") }
            if (lhs.onReply == nil) != (rhs.onReply == nil) { diff.append("onReply") }
            if lhs.feedLanded != rhs.feedLanded { diff.append("landed") }
            if lhs.visibleTop != rhs.visibleTop { diff.append("top \(lhs.visibleTop)>\(rhs.visibleTop)") }
            if lhs.appearance != rhs.appearance { diff.append("appearance") }
            print("PROBE differs \(rhs.message.id): \(diff.joined(separator: ", "))")
        }
        return same
    }

    nonisolated private static func sameInputs(_ lhs: GramRow, _ rhs: GramRow) -> Bool {
        lhs.message == rhs.message
            && lhs.isDownloadingFile == rhs.isDownloadingFile
            && lhs.downloadProgress?.received == rhs.downloadProgress?.received
            && lhs.downloadProgress?.total == rhs.downloadProgress?.total
            && lhs.isSaved == rhs.isSaved
            && lhs.expandedSegments == rhs.expandedSegments
            && lhs.fontScale == rhs.fontScale
            && lhs.startsGroup == rhs.startsGroup
            && lhs.endsGroup == rhs.endsGroup
            && lhs.localMachine == rhs.localMachine
            && lhs.viewer == rhs.viewer
            && lhs.resolvedReplyPreview == rhs.resolvedReplyPreview
            && lhs.isReplyHighlighted == rhs.isReplyHighlighted
            && (lhs.onReply == nil) == (rhs.onReply == nil)
            && (lhs.onTapReplyPreview == nil) == (rhs.onTapReplyPreview == nil)
            && (lhs.replySwipeController == nil) == (rhs.replySwipeController == nil)
            && (lhs.message.file?.isImage != true
                || (lhs.feedLanded == rhs.feedLanded
                    && lhs.visibleTop == rhs.visibleTop
                    && lhs.appearance == rhs.appearance))
    }

    private var mine: Bool { !message.isFromAgent }
    private var imageFile: GramFile? {
        guard viewer == .owner, let file = message.file, file.isImage else { return nil }
        return file
    }
    private var documentFile: GramFile? {
        guard let file = message.file, viewer == .guest || !file.isImage else { return nil }
        return file
    }
    /// The attachment drawn as a card in the text part, below any text: a document, or any
    /// file the store expired (image or not: there is no picture left to show).
    private var hasCard: Bool { documentFile != nil || message.expiredFile != nil }

    var body: some View {
        #if DEBUG
        let _ = GramRowRenders.record()
        let _ = Self._printChanges()
        let _ = print("PROBE row \(message.id) size \(String(describing: sizeClass)) scale \(displayScale) motion \(reduceMotion)")
        #endif
        let segments = GramText.segments(message.text)
        let hasTextPart = !segments.isEmpty || hasCard
        let rowContent = VStack(alignment: mine ? .trailing : .leading, spacing: 0) {
            if startsGroup && !mine {
                senderLine
                    .padding(.leading, GramBubble.groupIndent + 12)
                    .padding(.bottom, 2)
            }
            HStack(alignment: .bottom, spacing: GramBubble.groupIndent - GramBubble.avatarSize) {
                if !mine {
                    if endsGroup {
                        GramAvatar(name: message.from, size: GramBubble.avatarSize)
                    } else {
                        Color.clear.frame(width: GramBubble.avatarSize, height: GramBubble.avatarSize)
                    }
                }
                VStack(alignment: mine ? .trailing : .leading, spacing: 2) {
                    // The tail goes only on a part that ENDS IN TEXT: never on a picture, a
                    // bare file card, or a text + file card (the card comes last).
                    if hasTextPart {
                        chrome(textPart(segments), first: true,
                               tail: !segments.isEmpty && !hasCard && imageFile == nil)
                    } else if let preview = resolvedReplyPreview, imageFile != nil {
                        // Image-only reply: render its quoted reply header directly above the picture.
                        GramReplyQuoteView(
                            preview: preview,
                            mine: mine,
                            onTap: onTapReplyPreview.map { tap in { tap(preview.id) } }
                        )
                        .gramBubbleWidth(incoming: !mine, sizeClass: sizeClass)
                    }
                    if let image = imageFile {
                        chrome(imageCard(image), first: !hasTextPart, tail: false)
                    }
                }
                .overlay(alignment: mine ? .leading : .trailing) {
                    if viewer == .owner, let onReply, isHovered {
                        hoverReplyButton(action: onReply)
                            .alignmentGuide(mine ? .leading : .trailing) { dims in
                                mine ? dims[.trailing] + 8 : dims[.leading] - 8
                            }
                            .transition(AppMotion.opacityTransition)
                    }
                }
                // The message's drawn bubble(s), for UI tests that measure it (a line-limited
                // Text's own frame is not its drawn height). Children stay accessible.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("gram-bubble-\(message.id)")
            }
            if let status = statusLine {
                status
                    .font(Typography.app(11, .medium))
                    .foregroundStyle(statusForegroundColor)
                    .padding(.top, 3)
                    .padding(.trailing, 2)
                    .accessibilityIdentifier("gram-status-\(message.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        // Room for the saved badge, which sits above the bubble's top edge.
        .padding(.top, isSaved ? 12 : 0)
        .background {
            if isReplyHighlighted {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                    .fill(Palette.highlight.opacity(0.6))
                    .padding(.horizontal, -6)
                    .padding(.vertical, -4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }

        if viewer == .owner, let onReply {
            let interactiveRow = rowContent
                .contentShape(Rectangle())
                .onHover { hovering in
                    if isHovered != hovering { isHovered = hovering }
                }
            if let swipeController = replySwipeController {
                GramReplySwipeRow(
                    id: message.id,
                    controller: swipeController,
                    onReply: onReply
                ) {
                    interactiveRow
                }
            } else {
                interactiveRow
            }
        } else {
            rowContent
        }
    }

    private func hoverReplyButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Palette.textDim)
                .frame(width: 28, height: 28)
                .background(Palette.surfaceRaised, in: Circle())
                .overlay(Circle().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel("Reply")
        .accessibilityIdentifier("gram-hover-reply-\(message.id)")
        .help("Reply")
    }

    /// "name · machine": the bare name is its own Text (UI tests find it by its label) and
    /// the machine part is a separate span at 75 % opacity.
    private var senderLine: some View {
        HStack(spacing: 0) {
            Text(verbatim: message.senderAgentName)
            if let machine = message.senderMachine ?? (localMachine.isEmpty ? nil : localMachine) {
                Text(verbatim: " · \(machine)")
                    .opacity(0.75)
            }
        }
        .font(Typography.app(11))
        .foregroundStyle(Palette.textDim)
        .lineLimit(1)
    }

    /// One part of the message (its text card, or its picture) with what every part
    /// shares: the tail on the group's last text part, the saved badge on the first part,
    /// the context menu, and the width cap (`gramBubbleWidth`, of the width the avatar
    /// leaves). The cap is applied AFTER the background so a short bubble still hugs its text.
    /// `tail` says the part ends in text and is the message's last part; the tail then
    /// shows on the group's last message only, in the bubble's own fill.
    private func chrome<Content: View>(_ content: Content, first: Bool, tail: Bool) -> some View {
        content
            .gramBubbleTail(mine: mine, shown: tail && endsGroup)
            .overlay(alignment: .topTrailing) {
                ZStack {
                    if first && isSaved {
                        GramSavedBadge()
                            .offset(x: 15, y: -17)
                            .transition(AppMotion.badgeTransition(reduceMotion: reduceMotion))
                    }
                }
                .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: isSaved)
            }
            .onChange(of: isSaved) { _, _ in
                if first { AppHaptics.selection() }
            }
            // Never rebuilt by a feed pass while open (see StableContextMenu.swift); the
            // preview lifts the bubble's shape.
            .stableContextMenu(previewCornerRadius: GramBubble.radius) { menu }
            .gramBubbleWidth(incoming: !mine, sizeClass: sizeClass)
    }

    /// The message's one menu, on every part of it (the attachment cards included): the
    /// file's Save to Files (or, while the reader's download of it runs, its cancel), then
    /// the message actions.
    @StableMenuBuilder
    private var menu: [StableMenuItem] {
        if message.file != nil && viewer == .owner {
            if isDownloadingFile {
                StableMenuItem("Cancel Download", systemImage: "xmark.circle", action: onCancelDownload)
            } else {
                StableMenuItem("Save to Files", systemImage: "square.and.arrow.down", action: onSaveFile)
            }
        }
        if let onReply {
            StableMenuItem("Reply", systemImage: "arrowshape.turn.up.left", action: onReply)
        }
        if !message.text.isEmpty {
            StableMenuItem("Copy", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = message.text
            }
        }
        if viewer == .owner {
            StableMenuItem(isSaved ? "Unsave" : "Save", systemImage: isSaved ? "bookmark.slash" : "bookmark",
                           action: onToggleSave)
            StableMenuItem("Delete", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }

    /// The text and any card file (a document, or a file the store expired), drawn by the
    /// shared `GramTextPart`; the fold state is the page's.
    private func textPart(_ segments: [GramTextSegment]) -> some View {
        let preview = resolvedReplyPreview
        return GramTextPart(
            segments: segments,
            mine: mine,
            hasCard: hasCard,
            replyPreview: preview,
            onTapReplyPreview: preview.flatMap { p in
                onTapReplyPreview.map { tap in { tap(p.id) } }
            },
            isExpanded: { index in
                Binding(
                    get: { expandedSegments.contains(index) },
                    set: { open in onSetExpanded(index, open) }
                )
            },
            card: card(embedded:)
        )
    }

    /// The text part's file card: the document's, or the expired file's, which has nothing
    /// to open.
    @ViewBuilder
    private func card(embedded: Bool) -> some View {
        if let file = documentFile {
            fileCard(file, embedded: embedded)
        } else if let expired = message.expiredFile {
            GramExpiredFileCard(name: expired.name, byteCount: Int(clamping: expired.size), embedded: embedded,
                                identifier: viewer == .guest ? "guest-gram-expired-\(message.id)"
                                                             : GramExpiredFileCard.ownerIdentifier)
        }
    }

    private func fileCard(_ file: GramFile, embedded: Bool) -> some View {
        GramFileCard(
            name: file.name,
            kind: GramFileCard.kind(name: file.name, mime: file.mime),
            byteCount: Int(clamping: file.size),
            download: download,
            onOpen: onOpenFile,
            onSave: viewer == .owner ? onSaveFile : nil,
            embedded: embedded,
            identifier: viewer == .guest ? "guest-gram-file-\(message.id)" : GramFileCard.ownerIdentifier
        )
        // A second tap while its own download runs does nothing; the value says why.
        .disabled(isDownloadingFile)
    }

    private func imageCard(_ file: GramFile) -> some View {
        GramImageCard(
            name: file.name,
            byteCount: Int(clamping: file.size),
            // From memory on the first frame of a rebuilt row, so it never flashes the
            // placeholder or changes shape twice.
            thumbnail: thumbnail ?? GramThumbnails.cached(id: message.id),
            download: download,
            onOpen: onOpenFile,
            onSave: onSaveFile
        )
        .disabled(isDownloadingFile)
        #if DEBUG
        // For the UI tests: "preview" once the card draws its picture, "placeholder" before.
        // Its own element, so the card's value stays the spoken download state.
        .background {
            Color.clear
                .accessibilityElement()
                .accessibilityIdentifier("gram-image-preview-\(message.id)")
                .accessibilityLabel((thumbnail ?? GramThumbnails.cached(id: message.id)) == nil ? "placeholder" : "preview")
        }
        #endif
        // On screen (the feed has landed), and again when an open ends: an image over the
        // prefetch cap is cached by opening it.
        .task(id: isOnScreen && !isDownloadingFile) { await loadThumbnail() }
        // This card's own on-screen state, below the floating header (the rule the feed's
        // read tracking uses). Row-local: a picture entering or leaving the screen re-renders
        // this row alone, never the page and every other bubble with it.
        .onFeedPlacementChange(appearance: appearance, visibleTop: visibleTop > 0 ? visibleTop : nil) { placement in
            if onScreen != placement.onScreen { onScreen = placement.onScreen }
        }
        .onDisappear { if onScreen { onScreen = false } }
    }

    /// The image attachment's picture: from memory when the feed drew it before, else decoded
    /// from the download cache, which `onPrefetchImage` fills for an image under the prefetch
    /// cap and an open fills for the rest. Runs only while the card is on screen (the task
    /// is keyed on it); scrolling it away cancels a prefetch still queued or running (unless
    /// an open is waiting on it). A picture already decoded shows regardless (`imageCard`).
    private func loadThumbnail() async {
        guard imageFile != nil, thumbnail == nil else { return }
        if let hit = GramThumbnails.cached(id: message.id) {
            thumbnail = hit
            return
        }
        // Off screen, or an open of this file is running: the task restarts when that
        // changes (after an open the file is cached).
        guard isOnScreen, !isDownloadingFile else { return }
        // The disk cache lookup reads the file's metadata: off the main thread, so a card
        // scrolling on screen never stalls the scroll on disk I/O.
        let id = message.id
        let lookup = { await GramView.cachedOffMain(id) }
        if await lookup() == nil {
            // A card a fling only flies past never fetches: it must stay on screen a moment.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await onPrefetchImage()
        }
        guard !Task.isCancelled, let cached = await lookup() else { return }
        thumbnail = await GramThumbnails.load(id: message.id, url: cached.url,
                                              spec: GramCardMetrics.imageSize(sizeClass), scale: displayScale)
    }

    /// This row's open or save as its card draws and speaks it (`GramCardDownload.chunked`).
    private var download: GramCardDownload? {
        guard isDownloadingFile, message.file != nil else { return nil }
        return .chunked(downloadProgress)
    }

    /// Whether two messages (oldest first) belong to one group: the same side, and the same
    /// agent (theirs) or the same recipient (yours).
    static func sameRun(_ a: GramMessage, _ b: GramMessage) -> Bool {
        guard a.isFromAgent == b.isFromAgent else { return false }
        return a.isFromAgent ? a.from == b.from : a.to == b.to
    }

    /// Your post's state, first word semibold: who grabbed a queue item, the daemon's
    /// notification delivery status (herdr#808), whom a direct post went to (older daemons),
    /// or that a queue item is still waiting.
    private var statusLine: Text? {
        guard mine else { return nil }
        if let grabber = message.grabbedBy {
            return status("Grabbed", "by \(GramMessage.agentName(from: grabber))")
        }
        if let notification = message.notification {
            let parts = notification.displayParts
            if parts.rest.isEmpty {
                return Text(verbatim: parts.lead).fontWeight(.semibold)
            }
            return status(parts.lead, parts.rest)
        }
        if let to = message.to {
            return status("Delivered", "to \(GramMessage.agentName(from: to))")
        }
        return status("Unclaimed", "in the shared queue")
    }

    private var statusForegroundColor: Color {
        if message.grabbedBy != nil { return Palette.done }
        guard let notification = message.notification else { return Palette.textFaint }
        switch notification.status {
        case .deliveredInbox, .deliveredPrompt:
            return Palette.done
        case .agentBlocked:
            return Palette.waiting
        case .failed:
            return Palette.died
        case .pending, .agentOffline, .noTarget, .unknown:
            return Palette.textFaint
        }
    }

    private func status(_ verb: String, _ rest: String) -> Text {
        Text("\(Text(verbatim: verb).fontWeight(.semibold)) \(rest)")
    }

    static func age(from date: Date) -> String {
        let seconds = max(0, GramDates.clockNow().timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86400: return "\(Int(seconds / 3600))h"
        default: return "\(Int(seconds / 86400))d"
        }
    }
}

/// Metrics for Gram's message bubbles (round 3: option D's layout in herdr's colours).
enum GramBubble {
    static let radius: CGFloat = DesignTokens.Radius.group
    /// Agents' bubbles: surfaceRaised.
    static let inFill = Palette.surfaceRaised
    /// Your bubbles: the brand violet darkened so white text passes contrast.
    static let outFill = Color(hex: 0x5A4ED6)
    /// The sender's avatar beside an agent group's last bubble.
    static let avatarSize: CGFloat = 28
    /// How far an agent group sits in from the feed's edge: the avatar plus an 8 pt gap.
    static let groupIndent: CGFloat = 36
    /// The guest's Gram feed's width cap (#354 follow-up); the owner's feeds follow the
    /// conversation column on iPad and Mac (`conversationColumn`). About the
    /// width of a Messages conversation on iPad, so a long message wraps at a readable measure
    /// and your bubbles on the right stay near the agents' on the left.
    static let columnCap: CGFloat = 720
}

/// The bubble's tail: one smooth shape drawn BEHIND the bubble (no layered mask), curving
/// out of the bottom corner. Drawn for the left side in a 24 x 22 box whose x = 6 is the
/// bubble's edge; mirror it for the right.
struct BubbleTail: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24, sy = rect.height / 22
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy) }
        var path = Path()
        path.move(to: p(6, 0))
        path.addLine(to: p(6, 12))
        path.addCurve(to: p(0, 22), control1: p(6, 16.8), control2: p(3.8, 20.3))
        path.addCurve(to: p(24, 22), control1: p(7, 22.7), control2: p(14, 22.3))
        path.addLine(to: p(24, 0))
        path.closeSubpath()
        return path
    }
}

extension View {
    /// The spec's glass for floating chrome (nav capsules, the pill): Liquid Glass on
    /// iOS 26; before it, surfaceRaised at 72 % over a blur, with a hairline edge.
    /// Pass `interactive: false` on containers whose child `Button`s carry their own press
    /// style (`.barIcon` / `PaneHeaderCirclePressStyle`) so iOS 26's `.interactive()` glass
    /// gesture recognizer cannot swallow taps or stick inflated over a button.
    @ViewBuilder
    func gramGlass<S: InsettableShape>(_ shape: S, interactive: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background {
                shape.fill(Palette.surfaceRaised.opacity(0.72))
                    .background(.ultraThinMaterial, in: shape)
            }
            .overlay(shape.strokeBorder(Palette.hairline, lineWidth: 1).allowsHitTesting(false))
        }
    }
}

/// Gram's ground fading out downward where the feed meets the chrome above it: ground, ground
/// at 85 % by 55 %, then clear. Behind the owner's floating header, and at the top of a
/// guest's Gram tab.
struct GramGroundFade: View {
    var body: some View {
        LinearGradient(stops: [.init(color: Palette.ground, location: 0),
                               .init(color: Palette.ground.opacity(0.85), location: 0.55),
                               .init(color: Palette.ground.opacity(0), location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }
}

/// A feed's top sentinel once an older page failed: the failure and a retry, so the sentinel
/// becomes a tap target instead of spinning with nothing left to re-trigger it. The owner's
/// inbox and a guest's Gram tab; the caller's HStack lays out the icon and text.
struct GramPageFailureLabel: View {
    let message: String

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 12, weight: .semibold))
        Text("\(message) Tap to retry.")
    }
}

/// Gram's header floating over the feed: no band, the messages scroll on up under its glass
/// controls, over a ground fade that covers the status bar and the controls only. An OVERLAY,
/// not a safe-area bar or inset: the scroll view's safe area stays the page's own, so the
/// header cannot feed back into the feed's layout (with a safe-area bar, a feed squeezed
/// to about the bar's height on iPhone never finished laying out). The scroll CONTENT gets a
/// top margin of the header's height instead, so the feed opens and pages with its rows
/// below the controls, and the top of the history is never under them.
private struct GramFloatingHeader<Bar: View>: ViewModifier {
    let bar: Bar
    /// The header's height, as the scroll content's top margin. Only the bar's own content
    /// sets it; it remains independent of the feed's current content.
    @State private var barHeight: CGFloat = 0

    func body(content: Content) -> some View {
        // Keep the header stable as the feed switches between messages and "No matches".
        // Give it a higher sibling layer than the native scroll view, so the visible
        // search controls also own touches when the message feed returns.
        ZStack(alignment: .top) {
            VStack(spacing: 0) { content }
                .contentMargins(.top, barHeight, for: .scrollContent)
            bar
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if abs(height - barHeight) > 0.5 { barHeight = height }
                    }
                    .background {
                        GramGroundFade()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    // Above the header, the status bar's band is solid ground, not the top of
                    // the fade: stretched over iPhone Duo's 82 pt band (inner display held
                    // tall) the fade left the messages scrolled up there showing through,
                    // under the clock. Sized from the header's own distance to the window
                    // top, which is exactly the band (0 where the status bar is on the side).
                    .background(alignment: .top) {
                        GeometryReader { geometry in
                            let band = max(0, geometry.frame(in: .global).minY)
                            Palette.ground
                                .frame(width: geometry.size.width, height: band)
                                .offset(y: -band)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .accessibilitySortPriority(1)
                    .zIndex(1)
        }
        .accessibilityElement(children: .contain)
    }
}

private extension View {
    /// See `GramFloatingHeader`.
    func gramFloatingHeader<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        modifier(GramFloatingHeader(bar: bar()))
    }
}

// MARK: - Swipe-to-reply (UIKit pan on enclosing UIScrollView)

/// Single UIKit `UIPanGestureRecognizer` attached to the inbox `UIScrollView` for
/// rightward swipe-to-reply on owner rows (mirrors `RowSwipeController` in
/// `AgentFolderViews.swift` so vertical scrolling and nested horizontal code-block scroll
/// views stay untouched).
@MainActor
final class GramReplySwipeController: NSObject, UIGestureRecognizerDelegate {
    @Observable @MainActor
    final class Box {
        var offset: CGFloat = 0
        var triggered = false
    }

    static let triggerThreshold: CGFloat = 48
    private static let maxOffset: CGFloat = 72

    private let markers = NSHashTable<GramReplySwipeMarkerView>.weakObjects()
    private weak var scrollView: UIScrollView?
    private var pan: UIPanGestureRecognizer?
    private var activeBox: Box?
    private weak var activeMarker: GramReplySwipeMarkerView?
    private var crossedThreshold = false

    private static var spring: Animation? {
        AppMotion.smooth(reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    func add(_ marker: GramReplySwipeMarkerView) { markers.add(marker) }
    func remove(_ marker: GramReplySwipeMarkerView) {
        markers.remove(marker)
        if activeMarker === marker {
            activeBox?.offset = 0
            activeBox?.triggered = false
            activeBox = nil
            activeMarker = nil
            crossedThreshold = false
        }
    }

    func attach(_ scrollView: UIScrollView) {
        guard scrollView !== self.scrollView else { return }
        if let pan { pan.view?.removeGestureRecognizer(pan) }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        scrollView.addGestureRecognizer(pan)
        self.pan = pan
        self.scrollView = scrollView
    }

    private func row(at point: CGPoint, in view: UIView) -> GramReplySwipeMarkerView? {
        markers.allObjects.first { marker in
            marker.window != nil && marker.bounds.contains(view.convert(point, to: marker))
        }
    }

    private func isInsideNestedHorizontalScrollView(_ hit: UIView, stoppingAt container: UIView) -> Bool {
        var current: UIView? = hit
        while let view = current, view !== container {
            if let nested = view as? UIScrollView, nested.contentSize.width > nested.bounds.width + 1 {
                return true
            }
            current = view.superview
        }
        return false
    }

    private static func rubberBand(_ translation: CGFloat) -> CGFloat {
        let clamped = max(0, translation)
        let damped = clamped <= 52 ? clamped : 52 + (clamped - 52) * 0.25
        return min(maxOffset, damped)
    }

    @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: pan.view).x
        switch pan.state {
        case .began:
            guard let view = pan.view,
                  let marker = row(at: pan.location(in: view), in: view),
                  let targetBox = marker.box else { return }
            activeMarker = marker
            activeBox = targetBox
            crossedThreshold = false
            targetBox.offset = Self.rubberBand(translation)
            targetBox.triggered = false
        case .changed:
            guard let targetBox = activeBox else { return }
            targetBox.offset = Self.rubberBand(translation)
            let past = translation >= Self.triggerThreshold
            if past != crossedThreshold {
                crossedThreshold = past
                targetBox.triggered = past
                if past {
                    AppHaptics.impact(.light, intensity: 0.7)
                }
            }
        case .ended:
            guard let targetBox = activeBox else { return }
            let marker = activeMarker
            let shouldReply = crossedThreshold || (translation > 32 && pan.velocity(in: pan.view).x > 300)
            activeBox = nil
            activeMarker = nil
            crossedThreshold = false
            withAnimation(Self.spring) {
                targetBox.offset = 0
                targetBox.triggered = false
            }
            if shouldReply {
                marker?.onReply?()
            }
        case .cancelled, .failed:
            guard let targetBox = activeBox else { return }
            activeBox = nil
            activeMarker = nil
            crossedThreshold = false
            withAnimation(Self.spring) {
                targetBox.offset = 0
                targetBox.triggered = false
            }
        default:
            break
        }
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan, let pan, let view = pan.view else { return false }
        if let window = view.window, pan.location(in: window).x <= 24 { return false }
        let velocity = pan.velocity(in: view)
        guard velocity.x > 0, velocity.x > abs(velocity.y) * 1.5 else { return false }
        let location = pan.location(in: view)
        if let hit = view.hitTest(location, with: nil), isInsideNestedHorizontalScrollView(hit, stoppingAt: view) {
            return false
        }
        return row(at: location, in: view) != nil
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === scrollView?.panGestureRecognizer
    }
}

/// Owns and observes a single row's swipe `Box` so dragging one bubble redraws only that
/// row and off-screen rows release their boxes automatically.
private struct GramReplySwipeRow<Content: View>: View {
    let id: String
    let controller: GramReplySwipeController
    let onReply: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var box = GramReplySwipeController.Box()

    var body: some View {
        let progress = min(1, max(0, box.offset / GramReplySwipeController.triggerThreshold))
        content()
            .offset(x: box.offset)
            .background(alignment: .leading) {
                if box.offset > 1 {
                    Image(systemName: "arrowshape.turn.up.left")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(box.triggered ? Palette.text : Palette.textDim)
                        .frame(width: 28, height: 28)
                        .background(Palette.surfaceRaised, in: Circle())
                        .overlay(Circle().strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline))
                        .scaleEffect(0.75 + 0.25 * progress)
                        .opacity(Double(progress))
                        .padding(.leading, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .background {
                GramReplySwipeMarker(id: id, box: box, controller: controller, onReply: onReply)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

private struct GramReplySwipeMarker: UIViewRepresentable {
    let id: String
    let box: GramReplySwipeController.Box
    let controller: GramReplySwipeController
    let onReply: () -> Void

    func makeUIView(context: Context) -> GramReplySwipeMarkerView {
        let view = GramReplySwipeMarkerView()
        view.isUserInteractionEnabled = false
        view.controller = controller
        view.rowID = id
        view.box = box
        view.onReply = onReply
        return view
    }

    func updateUIView(_ view: GramReplySwipeMarkerView, context: Context) {
        if view.rowID != id { view.rowID = id }
        view.box = box
        view.controller = controller
        view.onReply = onReply
    }
}

final class GramReplySwipeMarkerView: UIView {
    weak var controller: GramReplySwipeController?
    weak var box: GramReplySwipeController.Box?
    var rowID = ""
    var onReply: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            controller?.add(self)
            attachEnclosingScrollView()
        } else {
            controller?.remove(self)
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if window != nil {
            attachEnclosingScrollView()
        }
    }

    private func attachEnclosingScrollView() {
        var current = superview
        while let view = current {
            if let scrollView = view as? UIScrollView {
                controller?.attach(scrollView)
                return
            }
            current = view.superview
        }
    }
}
