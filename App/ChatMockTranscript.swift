#if DEBUG
import Foundation
import HerdrKit
import SwiftUI

/// The `chatview` mock's root: the Agents home over `ChatMockTransport`, with the omp agent
/// `herdr-app` blocked on a question. Each launch starts from the Settings default named by
/// `HERDR_MOCK_CHAT_OPENS_IN` (`chat` unless set); the column width starts from its default
/// in every mock run (`HerdrApp.init`).
struct ChatViewMockHome: View {
    /// Once per configuration (`UITestConfig.cached`): a reused app's next test starts from
    /// its own `HERDR_MOCK_CHAT_OPENS_IN`, as a fresh launch does.
    private static var freshPreference: Void {
        UITestConfig.cached {
            UserDefaults.standard.set(UITestConfig.environment["HERDR_MOCK_CHAT_OPENS_IN"] ?? ChatPreference.chat,
                                      forKey: ChatPreference.key)
        }
    }

    @State private var client: HerdrClient = {
        _ = ChatViewMockHome.freshPreference
        return HerdrClient(transport: ChatMockTransport())
    }()

    /// `HERDR_MOCK_WINDOW_WIDTH`: the home in a narrower window than the simulator's, which a
    /// UI test cannot resize (a small iPadOS window, still regular width).
    private let windowWidth = UITestConfig.environment["HERDR_MOCK_WINDOW_WIDTH"].flatMap(Double.init)
        .map { CGFloat($0) }

    var body: some View {
        TerminalHomeView(client: client, onDisconnect: {}, hostKey: "chat-mock",
                         onTrustHostKey: { _ in false },
                         livePaneIDs: [ChatMockTransport.paneID, "w9:p2", "w9:p3"])
            .overlay(alignment: .top) {
                if UITestConfig.environment["HERDR_RENDER_COUNTERS"] == "1" {
                    RosterRenderProbe().font(.system(size: 6)).allowsHitTesting(false)
                }
            }
            .frame(width: windowWidth)
            // `HERDR_SNAPSHOT_STRESS`: hours of use played over this home (`SnapshotStress`).
            .task { SnapshotStress.startIfRequested() }
            .overlay(alignment: .topLeading) {
                if ChatMockPromptLog.enabled {
                    ChatMockPromptLogProbe()
                    ChatMockPromptLogReplyFrameProbe()
                }
                if UITestConfig.environment["HERDR_CHAT_UX_TOOLS"] == "1" { ChatUXToolsSendProbe() }
            }
    }
}

/// For the UI tests (`HERDR_MOCK_PROMPT_LOG`): the prompt log ids herdr was asked to mark read,
/// in order, as a LABEL ("none" until the first), so a test can tell a mark the app sent on its
/// own from none without opening prompt history over the chat.
private struct ChatMockPromptLogProbe: View {
    @State private var marked: [String] = []

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("chat-mock-prompt-log-marked")
            .accessibilityLabel(marked.isEmpty ? "none" : marked.joined(separator: ","))
            .onReceive(NotificationCenter.default.publisher(for: ChatMockPromptLog.markedNotification)) { _ in
                marked = ChatMockPromptLog.shared.marked
            }
    }
}

/// For `ChatUXSmokeTests`: records real terminal key/text/prompt RPCs sent over the mock
/// transport while `HERDR_CHAT_UX_TOOLS=1`, so UI tests verify which pane received each key.
private struct ChatUXToolsSendProbe: View {
    @State private var sends: [String] = ChatUXSmoke.recordedTerminalSends

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("chat-ux-terminal-sends")
            .accessibilityLabel(sends.isEmpty ? "none" : sends.joined(separator: ";"))
            .onReceive(NotificationCenter.default.publisher(for: ChatUXSmoke.terminalSendNotification)) { _ in
                sends = ChatUXSmoke.recordedTerminalSends
            }
    }
}

/// For the UI tests (`HERDR_MOCK_PROMPT_LOG`): the logged reply row's global vertical span
/// (`minY,maxY`, or `"none"` when not drawn), measured by plain SwiftUI geometry
/// (`frame(in: .global)`) and independent of `ChatReplySeenProbe` / `PromptLogSeenViewport`.
private struct ChatMockPromptLogReplyFrameProbe: View {
    @State private var span = ChatMockPromptLog.shared.replySpan

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("chat-mock-prompt-log-reply-frame")
            .accessibilityLabel(label)
            .onReceive(NotificationCenter.default.publisher(for: ChatMockPromptLog.replySpanNotification)) { _ in
                span = ChatMockPromptLog.shared.replySpan
            }
    }

    private var label: String {
        guard let span else { return "none" }
        return "\(span.minY),\(span.maxY)"
    }
}

/// `HERDR_MOCK_PROMPT_LOG=1`: the `chatview` mock's server advertises `prompt_log` and logs one
/// finished, unread prompt to herdr-app: question 37 of the filler, whose reply preview is
/// that turn's reply, so the chat drawing that reply on screen proves it seen
/// (`PromptLogAutoRead`). `prompt_log.mark_read` records what it marks (the probe above).
final class ChatMockPromptLog: @unchecked Sendable {
    struct ReplySpan: Equatable, Sendable {
        let minY: Double
        let maxY: Double
    }

    static var enabled: Bool { UITestConfig.environment["HERDR_MOCK_PROMPT_LOG"] == "1" }
    /// One log per configuration (`UITestConfig.cached`): a reused app's next test starts
    /// with nothing marked read, as a fresh launch does.
    static var shared: ChatMockPromptLog { UITestConfig.cached { ChatMockPromptLog() } }
    static let markedNotification = Notification.Name("ChatMockPromptLog.marked")
    static let replySpanNotification = Notification.Name("ChatMockPromptLog.replySpan")
    /// The pong's capability, when enabled.
    static var capability: String { enabled ? #","prompt_log":true"# : "" }
    /// The logged prompt: question 37 of the filler.
    static let question = 37
    /// The transcript entry id of question 37's reply (`ChatMockConversation.buildTurns`).
    static var replyEntryID: String { "f\(question)r" }

    private let lock = NSLock()
    private var read: [String] = []
    private var revision: UInt64 = 1
    private var latestReplySpan: ReplySpan?

    /// The ids marked read so far, in order.
    var marked: [String] { lock.withLock { read } }

    /// The logged reply row's global vertical span, or nil when not drawn.
    var replySpan: ReplySpan? { lock.withLock { latestReplySpan } }

    func setReplySpan(_ span: ReplySpan?) {
        let changed = lock.withLock { () -> Bool in
            if latestReplySpan == span { return false }
            latestReplySpan = span
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.replySpanNotification, object: nil)
        }
    }

    /// `prompt_log.list`: the one entry, read once marked.
    func list(id: String) -> String {
        let n = Self.question
        let asked = ChatMockConversation.fillerAt(n)
        let entryID = "pl-q\(n)"
        let (isRead, rev) = lock.withLock { (read.contains(entryID), revision) }
        let entry: [String: Any] = [
            "id": entryID, "created_unix_ms": asked, "pane_id": ChatMockTransport.paneID,
            "agent": "omp", "agent_name": "herdr-app", "author": "owner", "via": "chat",
            "text": "Synthetic question \(n): is check \(n) green?", "text_truncated": false,
            "state": "replied", "replied_unix_ms": asked + 61_000, "reply": "Check \(n) is green.",
            "read": isRead, "needs_you": false,
        ]
        return ChatMockConversation.encode(id: id, result: [
            "entries": [entry], "open": 0, "unread": isRead ? 0 : 1, "revision": rev,
        ])
    }

    /// `prompt_log.mark_read`: records the ids (or all) as read.
    func markRead(id: String, params: [String: Any]) -> String {
        let ids = params["all"] as? Bool == true ? ["pl-q\(Self.question)"] : params["ids"] as? [String] ?? []
        let (count, rev) = lock.withLock { () -> (Int, UInt64) in
            let fresh = ids.filter { !read.contains($0) }
            read += fresh
            revision += 1
            return (fresh.count, revision)
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.markedNotification, object: nil) }
        return ChatMockConversation.encode(id: id, result: ["marked": count, "revision": rev])
    }

    /// `prompt_log.changed`: started, then open until cancelled.
    func changes() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(#"{"id":"mock","result":{"type":"subscription_started"}}"#)
            continuation.onTermination = { _ in }
        }
    }
}

/// The `chatview` screenshot mock and UI-test host: a synthetic omp conversation served as
/// `agent.transcript` pages, the way herdr pages a session file (turns, newest page first,
/// `before` cursors, a pending question). Every word is made up for the mock.
///
/// One conversation per process for the owner (agent `herdr-app`) and one for the guest
/// (agent `llm-opt`, as a guest sees it: no notes, no step details). Both can be answered
/// through `agent.answer`; the guest's only on a host that lets guests answer
/// (`GuestMockTransport.ownerOnlyAnswers` withholds `answerable` from the guest).
final class ChatMockConversation: @unchecked Sendable {
    enum Audience { case owner, guest }

    /// One conversation of each per configuration (`UITestConfig.cached`): a reused app's
    /// next test starts from the conversation as written, as a fresh launch does.
    static var owner: ChatMockConversation { UITestConfig.cached { ChatMockConversation(audience: .owner) } }
    static var guest: ChatMockConversation { UITestConfig.cached { ChatMockConversation(audience: .guest) } }

    /// `HERDR_MOCK_CHAT_ANSWER=<code>`: `agent.answer` refuses with that error code (the
    /// "Answer in Terminal" fallback); unset, it answers.
    static var answerRefusal: String? { UITestConfig.environment["HERDR_MOCK_CHAT_ANSWER"] }
    /// `HERDR_MOCK_CHAT_ANSWERED=<option>`: the owner's question starts answered, so the
    /// agent is not blocked on a menu and a reply goes out as a prompt (`agent.prompt`).
    private static var answeredAtLaunch: String? { UITestConfig.environment["HERDR_MOCK_CHAT_ANSWERED"] }
    /// `HERDR_MOCK_CHAT_DISMISS=1`: the pending ask (plain or form) is `dismissable`, and
    /// `agent.dismiss_ask` cancels it. Unset, herdr is one without Dismiss.
    static var dismissable: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_DISMISS"] == "1" }
    /// `HERDR_MOCK_CHAT_DISMISS_ANSWER=<code>`: `agent.dismiss_ask` refuses with that code.
    static var dismissRefusal: String? { UITestConfig.environment["HERDR_MOCK_CHAT_DISMISS_ANSWER"] }
    /// `HERDR_MOCK_CHAT_MATH=1` (owner): a finished turn between the CI turn and the scroll
    /// turn whose reply holds TeX: the owner's sentence with an inline `$…$` formula, a table
    /// cell formula, a display `$$…$$` block, and prices and `$HOME` that stay prose.
    static var math: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_MATH"] == "1" }
    /// `HERDR_MOCK_CHAT_CALLOUTS=1`: a finished owner turn whose reply holds omp block
    /// directives: a titled warning, an untitled tip around a list and code, a collapsed
    /// details block, and `::::tabs` with two `:::tab` sections.
    static var callouts: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_CALLOUTS"] == "1" }
    /// `HERDR_MOCK_CHAT_VISUALS=1`: a finished owner turn with invented shop/studio data
    /// exercising `:::chart` (line, bars, ranking, parts, change, timeline, heatmap, scatter,
    /// stacked), `:::stats`, `:::steps`, and `:::tree`.
    static var visuals: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_VISUALS"] == "1" }
    /// `HERDR_MOCK_CHAT_SIMPLE=1` (or `long`): invented conversations for comparing Simple
    /// View and Show Details. `1` has 3 turns; `long` has a 24-step finished work group
    /// followed by a result-first answer and an approval question.
    static var simpleViewMode: String? { UITestConfig.environment["HERDR_MOCK_CHAT_SIMPLE"] }
    static var simpleView: Bool { simpleViewMode == "1" || simpleViewMode == "long" }
    /// `HERDR_MOCK_CHAT_STREAM_CHART=<seconds>`: serves an in-progress reply with an unclosed
    /// `:::chart` block for `<seconds>` seconds, then closes the block and finishes the turn.
    static var streamChartSeconds: TimeInterval? {
        UITestConfig.environment["HERDR_MOCK_CHAT_STREAM_CHART"]
            .flatMap(Double.init)
            .flatMap { $0 > 0 ? $0 : nil }
    }
    /// `HERDR_MOCK_CHAT_IMAGES=1` (or `unsupported`): adds a finished reply turn with inline
    /// Markdown + HTML local images (PNG thumbnail, GIF `thumbnail_unavailable` fallback,
    /// `not_found` fallback chip, and a fenced code block that must not render as an image).
    /// `1` advertises `transcript_images`; `unsupported` omits it to test the legacy fallback.
    /// `web` ends the chat with a reply with pictures from the web instead (`webImagesTurn`).
    static var imagesMode: String? { UITestConfig.environment["HERDR_MOCK_CHAT_IMAGES"] }
    static var images: Bool { imagesMode == "1" || imagesMode == "unsupported" }
    static var imagesCapability: String { imagesMode == "1" ? #","transcript_images":true"# : "" }
    /// `HERDR_MOCK_CHAT_ATTACHMENTS=1`: adds two finished owner turns with sent Gram
    /// attachments (a 2-image prompt and a 5-attachment prompt with 3 images + 2 files)
    /// to exercise the 7B thumbnail strip, "+N files" expansion, and 1C image viewer.
    static var attachments: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_ATTACHMENTS"] == "1" }
    /// `HERDR_MOCK_CHAT_GITMOOT=1` (or `unsupported`): adds a turn with a single-message
    /// and a multi-message Gitmoot note. `1` advertises `gitmoot_message_show` and serves
    /// full messages (including one `gitmoot_message_not_found` error); `unsupported` omits
    /// the capability to exercise the fallback sheet.
    static var gitmootMode: String? { UITestConfig.environment["HERDR_MOCK_CHAT_GITMOOT"] }
    static var chatBoard: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_BOARD"] == "1" }
    /// `HERDR_MOCK_CHAT_INLINE_PAGES=1`: serves a finished reply with three invented interactive
    /// HTML pages (`ChatMockInlinePages`) backed by `fs.stat_file` / `fs.read_range`.
    static var inlinePages: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_INLINE_PAGES"] == "1" }
    static var inlinePagesCapability: String { inlinePages ? #","fs_read_range":true"# : "" }
    /// `HERDR_MOCK_JOB_TIMELINE=1`: serves an invented conversation with an ended job timeline,
    /// a 14-report folded timeline, and a live 4-report running timeline.
    static var jobTimeline: Bool { UITestConfig.environment["HERDR_MOCK_JOB_TIMELINE"] == "1" }
    /// `HERDR_MOCK_GUEST_MESSAGES=1`: serves an invented conversation showing left-aligned
    /// guest bubbles (long folded MCP message with known app when `HERDR_MOCK_SHARE_LINKS=1`
    /// and `HERDR_MOCK_ACCOUNT_PEOPLE=1`, short HerdrUp guest message, and unknown-app MCP
    /// message) alongside the reader's own right-aligned messages.
    static var guestMessages: Bool { UITestConfig.environment["HERDR_MOCK_GUEST_MESSAGES"] == "1" }
    static var gitmoot: Bool { gitmootMode == "1" || gitmootMode == "unsupported" }
    static var gitmootCapability: String { (gitmootMode == "1" || chatBoard) ? #","gitmoot_message_show":true"# : "" }
    /// `HERDR_MOCK_CHAT_COMPACTING=<seconds>`: serves a transcript with `compacting` active
    /// for `<seconds>` seconds from the first transcript read, then clears `compacting` and
    /// appends a `summary` entry with token counts (`163k → 35k`).
    static var compactingSeconds: TimeInterval? {
        UITestConfig.environment["HERDR_MOCK_CHAT_COMPACTING"]
            .flatMap(Double.init)
            .flatMap { $0 > 0 ? $0 : nil }
    }
    static var compactingCapability: String {
        compactingSeconds != nil ? #","transcript_compacting":true"# : ""
    }
    /// `HERDR_CHAT_UX_REVIEW_LATE_VERDICT=1`: herdr serves a finished review's last cached
    /// export first and the refreshed, final one from the next read on (its verdict reply).
    static var reviewLateVerdict: Bool { UITestConfig.environment["HERDR_CHAT_UX_REVIEW_LATE_VERDICT"] == "1" }

    let audience: Audience
    private let lock = NSLock()
    private var answered: String?
    /// omp's `details.answers` once the form (`ChatMockAskForm`) was answered.
    private var formAnswers: [[String: String]]?
    /// `agent.dismiss_ask` cancelled the ask: omp's result reads cancelled.
    private var dismissed = false
    /// Reads of each review's conversation (`HERDR_CHAT_UX_REVIEW_LATE_VERDICT`).
    private var reviewReads: [String: Int] = [:]
    /// What came after the written conversation, oldest first, as omp appends it to the session
    /// file: turns of work (`HERDR_MOCK_CHAT_GROWTH`) and prompts sent through `agent.prompt`.
    /// Append-only, so an `after` cursor (a turn count) always names the same turns.
    private var appended: [Appended] = []
    private enum Appended {
        /// Turn `n` of `grownTurn`.
        case work(Int)
        /// A prompt as the agent records it: trimmed.
        case prompt(text: String, ms: UInt64)
        /// A compaction summary appended once `HERDR_MOCK_CHAT_COMPACTING` elapses.
        case compacted(ms: UInt64)
    }
    private var compactingStartedAt: Date?
    private var compactingDone = false
    private var streamChartStartedAt: Date?
    private var streamChartDone = false
    /// `HERDR_MOCK_CHAT_GROWTH=<n>` (owner): omp keeps working, so each live (`after`) refresh
    /// finds `n` more turns, the way an agent left running for hours fills its transcript. The
    /// snapshot stress run (`SnapshotStress`) uses it; unset, the conversation stays as written.
    private static var growthPerRefresh: Int {
        UITestConfig.environment["HERDR_MOCK_CHAT_GROWTH"].flatMap(Int.init) ?? 0
    }
    static var grows: Bool { growthPerRefresh > 0 }
    /// Turns of work `growthPerRefresh` or `grow()` appended so far.
    private var grown = 0
    /// One more turn of work, which the next refresh finds (the in-app tests).
    func grow() {
        lock.withLock {
            appended.append(.work(grown))
            grown += 1
        }
    }
    /// `HERDR_MOCK_CHAT_LONG_RUN=1` (owner): one prompt before the mockup's turns that ran 900
    /// steps, so whole older pages hold nothing but its steps.
    private static var longRun: Bool { UITestConfig.environment["HERDR_MOCK_CHAT_LONG_RUN"] == "1" }

    private init(audience: Audience) {
        self.audience = audience
        answered = audience == .owner ? Self.answeredAtLaunch : nil
    }

    var askID: String { audience == .owner ? "call_ask_merge" : "call_ask_bench" }
    var question: String {
        audience == .owner ? "Merge #305 and update the servers?" : "Post these to the team bench sheet?"
    }
    var options: [String] {
        audience == .owner ? ["Yes, merge and deploy", "Not yet"] : ["Yes, post them", "No, keep them here"]
    }

    var isAnswered: Bool { lock.withLock { settled } }

    /// The question no longer blocks omp: answered, or (a form) ended unanswered. Under `lock`.
    private var settled: Bool {
        answered != nil || formAnswers != nil || dismissed
            || (ChatMockAskForm.enabled && ChatMockAskForm.endedStatus != nil)
    }

    // MARK: Requests

    /// `agent.transcript`: the newest page, an older page (`before`), or a live refresh
    /// (`after`). Like herdr, an `after` page carries only what came since its cursor and
    /// re-sends the newest agent turn (its question may have been answered since), never
    /// older history: the client appends entries it has not seen at the tail, so older
    /// turns there would draw below the conversation.
    func transcript(id: String, params: [String: Any]) -> String {
        if let subagent = params["subagent"] as? String {
            return subagentTranscript(id: id, subagent: subagent)
        }
        if let review = params["review"] as? String {
            return reviewTranscript(id: id, review: review)
        }
        let limit = max(1, min(params["limit"] as? Int ?? 20, 50))
        let (turns, sent, compacting) = lock.withLock { () -> ([[[String: Any]]], Set<Int>, [String: Any]?) in
            // A live refresh finds the agent's newest work (`HERDR_MOCK_CHAT_GROWTH`).
            if audience == .owner, Self.growthPerRefresh > 0, params["before"] == nil, params["after"] != nil {
                for _ in 0..<Self.growthPerRefresh {
                    appended.append(.work(grown))
                    grown += 1
                }
            }
            var compactingPayload: [String: Any]?
            if let duration = Self.compactingSeconds, params["before"] == nil {
                let now = Date()
                if compactingStartedAt == nil { compactingStartedAt = now }
                if let started = compactingStartedAt {
                    if !compactingDone, now.timeIntervalSince(started) >= duration {
                        compactingDone = true
                        appended.append(.compacted(ms: Self.ms(now)))
                    }
                    if !compactingDone {
                        compactingPayload = [
                            "since_ms": Self.ms(started),
                            "reason": "auto",
                            "manual": false,
                        ]
                    }
                }
            }
            if let duration = Self.streamChartSeconds, params["before"] == nil {
                let now = Date()
                if streamChartStartedAt == nil { streamChartStartedAt = now }
                if let started = streamChartStartedAt, !streamChartDone, now.timeIntervalSince(started) >= duration {
                    streamChartDone = true
                }
            }
            let built = buildTurns()
            return (built.turns, built.sent, compactingPayload)
        }
        let start: Int
        let end: Int
        let after = (params["before"] as? String) == nil ? params["after"] as? String : nil
        let isAfter = after != nil
        if let before = params["before"] as? String {
            guard before.hasPrefix("t"), let index = Int(before.dropFirst()), index <= turns.count else {
                return Self.error(id: id, code: "cursor_expired", message: "unknown cursor")
            }
            end = index
            start = max(0, end - limit)
        } else if let after {
            guard after.hasPrefix("a"), let seen = Int(after.dropFirst()), seen <= turns.count else {
                return Self.error(id: id, code: "cursor_expired", message: "unknown cursor")
            }
            end = turns.count
            // Re-send from the newest agent turn before the cursor: sent prompts are not
            // agent turns.
            start = (0..<seen).last(where: { !sent.contains($0) }) ?? 0
        } else {
            end = turns.count
            start = max(0, end - limit)
        }
        let entries = turns[start..<end].flatMap { $0 }
        var result: [String: Any] = [
            "type": "agent_transcript",
            "agent": audience == .owner ? "herdr-app" : "llm-opt",
            "pane_id": audience == .owner ? ChatMockTransport.paneID : GuestMockTransport.access.agentTarget,
            "session_id": "mock-session",
            "entries": entries,
            "before": !isAfter && start > 0 ? "t\(start)" : NSNull(),
            "after": "a\(turns.count)",
            "working": NSNull(),
            "pending_ask": NSNull(),
        ]
        if let compacting {
            result["compacting"] = compacting
        } else if Self.jobTimeline {
            result["working"] = [
                "intent": "Waiting for the release build",
                "tool": "wait",
                "since_ms": Self.today(16, 42),
            ]
        } else if Self.compactingSeconds != nil {
            result["compacting"] = NSNull()
        }
        if Self.streamChartSeconds != nil {
            if !lock.withLock({ streamChartDone }) {
                result["working"] = [
                    "intent": "Drawing December sales chart",
                    "tool": "write",
                    "since_ms": Self.today(16, 15),
                ]
            }
        } else if Self.simpleView {
            if Self.simpleViewMode == "long" {
                result["pending_ask"] = [
                    "id": "sv_long_ask",
                    "questions": [[
                        "id": "deploy",
                        "question": "Approve deploying release 1.4 to production?",
                        "options": ["Approve", "Not yet"],
                        "multi": false,
                    ]],
                    "answerable": true,
                    "dismissable": false,
                ]
            } else {
                result["working"] = [
                    "intent": "Run supplier stock check",
                    "tool": "bash",
                    "since_ms": Self.today(16, 10),
                ]
                result["pending_ask"] = [
                    "id": "sv2ask",
                    "questions": [[
                        "id": "reorder",
                        "question": "Order 200 large gift boxes from the supplier?",
                        "options": ["Yes, order 200", "Wait until Monday"],
                        "multi": false,
                    ]],
                    "answerable": true,
                    "dismissable": false,
                ]
            }
        } else if Self.jobTimeline {
            result["working"] = [
                "intent": "Waiting for the release build",
                "tool": "wait",
                "since_ms": Self.today(16, 42),
            ]
        } else if Self.compactingSeconds != nil {
            // Compaction mock keeps `working` null so UI tests verify `chat-compacting`
            // renders even while the agent reports idle.
        } else if audience == .owner, ChatMockSignIn.enabled {
            // Nothing runs and nothing is asked before the first message.
        } else if lock.withLock({ settled }) {
            result["working"] = ["intent": audience == .owner ? "Merging #305" : "Posting to the bench sheet",
                                 "tool": "bash",
                                 "since_ms": Self.today(16, 52)]
        } else if ChatMockAskForm.enabled {
            result["pending_ask"] = [
                "id": askID,
                "questions": ChatMockAskForm.questions,
                "answerable": false,
                "form": ChatMockAskForm.form,
                // No herdr with form asks withholds them from guests: an owner-only host
                // (`HERDR_MOCK_GUEST_OWNER_ANSWERS`) says so by refusing `agent.answer_form`.
                "form_answerable": ChatMockAskForm.answerable,
                "dismissable": Self.dismissable,
            ]
        } else {
            result["pending_ask"] = [
                "id": askID,
                "questions": [["question": question, "options": options, "multi": false, "recommended": 0]],
                "answerable": audience == .owner || !GuestMockTransport.ownerOnlyAnswers,
                "dismissable": Self.dismissable,
            ]
        }
        if let subagents = subagents {
            result["subagents"] = subagents
        }
        if let reviews = reviews {
            result["reviews"] = reviews
        }
        if let ciChecks = ciChecks {
            result["ci_checks"] = ciChecks
        }
        return Self.encode(id: id, result: result)
    }

    // MARK: Subagents

    /// `HERDR_CHAT_UX_SUBAGENTS=1`: omp's `task` tool has two reviewers running and one
    /// render finished, ordered as herdr sends them (running first, newest first). A guest
    /// gets no assignment and no transcript to open.
    private var subagents: [[String: Any]]? {
        guard UITestConfig.environment["HERDR_CHAT_UX_SUBAGENTS"] == "1" || Self.chatBoard else { return nil }
        let owner = audience == .owner
        let now = Self.launchMs
        func subagent(_ id: String, agent: String, label: String, status: String, startedAgo: UInt64,
                      finishedAgo: UInt64? = nil, intent: String? = nil) -> [String: Any] {
            // A nil field goes out as JSON null, as herdr sends it.
            let fields: [String: Any?] = [
                "id": id, "agent": agent, "label": label,
                "task": owner ? "\(label) for the chat round 3 changes." : nil,
                "status": status, "started_ms": now - startedAgo,
                "finished_ms": finishedAgo.map { now - $0 },
                "duration_ms": finishedAgo.map { startedAgo - $0 },
                "last_intent": intent, "last_ms": intent == nil ? nil : now - 5_000,
                "has_transcript": owner,
            ]
            return fields.mapValues { $0 ?? NSNull() }
        }
        return [
            subagent("DaemonHeadReview", agent: "reviewer", label: "Review the daemon head", status: "running",
                     startedAgo: 40_000, intent: "Running cargo test"),
            subagent("AppHeadReview", agent: "reviewer", label: "Review the app head", status: "running",
                     startedAgo: 125_000, intent: "Reading ChatView.swift"),
            subagent("MermaidRender", agent: "task", label: "Render the diagram", status: "completed",
                     startedAgo: 600_000, finishedAgo: 300_000),
        ]
    }

    /// When the mock launched (or a reused app was reset for this test): the subagents' times
    /// stay put across polls, as herdr's do.
    private static var launchMs: UInt64 { UITestConfig.cached { ms(Date()) } }

    /// `agent.transcript` with `subagent`: that subagent's own conversation, one turn (its
    /// assignment and its answer so far). A guest is refused like a forged target.
    private func subagentTranscript(id: String, subagent: String) -> String {
        guard audience == .owner,
              let fixture = subagents?.first(where: { $0["id"] as? String == subagent }) else {
            return Self.error(id: id, code: "subagent_not_found", message: "no such subagent")
        }
        let started = fixture["started_ms"] as? UInt64 ?? Self.launchMs
        let result: [String: Any] = [
            "type": "agent_transcript",
            "agent": "herdr-app",
            "pane_id": ChatMockTransport.paneID,
            "session_id": "mock-subagent-\(subagent)",
            "entries": [
                Self.entry("\(subagent)-task", started, ["kind": "user",
                                                          "text": fixture["task"] as? String ?? subagent]),
                Self.entry("\(subagent)-reply", started + 2_000, ["kind": "reply", "final": true,
                                                                   "text": "\(subagent) fixture conversation."]),
            ],
            "before": NSNull(),
            "after": "a1",
            "working": NSNull(),
            "pending_ask": NSNull(),
            "model": ["provider": "fixture", "id": "fixture-subagent-model", "thinking_level": "medium"],
        ]
        return Self.encode(id: id, result: result)
    }

    // MARK: Gitmoot reviews

    /// `HERDR_CHAT_UX_REVIEWS=1`: the agent requested two gitmoot reviews, ordered as herdr
    /// sends them (pending first, newest first): one running in a remote Rust sandbox, one
    /// approved on this machine with no findings. A guest gets no summary and no transcript.
    private var reviews: [[String: Any]]? {
        guard UITestConfig.environment["HERDR_CHAT_UX_REVIEWS"] == "1" || Self.chatBoard else { return nil }
        let owner = audience == .owner
        let now = Self.launchMs
        func review(_ runID: String, repo: String, pr: UInt64, reviewer: String, status: String,
                    location: String, machine: String? = nil, sandbox: String? = nil, requestedAgo: UInt64,
                    finishedAgo: UInt64? = nil, summary: String? = nil, findings: Int? = nil) -> [String: Any] {
            // A nil field goes out as JSON null, as herdr sends it.
            let fields: [String: Any?] = [
                "run_id": runID, "repo": repo, "pull_request": pr, "head_sha": "18ee9537d62f",
                "reviewer": reviewer, "model": "fixture-review-model", "status": status,
                "location": location, "machine": machine, "sandbox": sandbox,
                "requested_ms": now - requestedAgo, "finished_ms": finishedAgo.map { now - $0 },
                "summary": owner ? summary : nil, "findings": findings,
                "has_transcript": owner,
            ]
            return fields.mapValues { $0 ?? NSNull() }
        }
        return [
            review("local-review-herdr-697-1", repo: "fixture/herdr", pr: 697, reviewer: "herdr-astra-review",
                   status: "running", location: "remote", sandbox: "gitmoot-omp-review-rust-v1",
                   requestedAgo: 95_000),
            review("local-review-herdrup-1112-1", repo: "fixture/herdrup", pr: 1112,
                   reviewer: "herdrup-kimi-review", status: "approved", location: "local", machine: "fixture-host",
                   requestedAgo: 900_000, finishedAgo: 420_000, summary: "No blocking issues.", findings: 0),
        ]
    }

    /// `agent.transcript` with `review`: that review's conversation, one turn (the reviewer's
    /// prompt, one tool call, its answer so far). A guest is refused like a forged target.
    private func reviewTranscript(id: String, review: String) -> String {
        guard audience == .owner,
              let fixture = reviews?.first(where: { $0["run_id"] as? String == review }) else {
            return Self.error(id: id, code: "review_not_found", message: "no such review")
        }
        let requested = fixture["requested_ms"] as? UInt64 ?? Self.launchMs
        let pr = fixture["pull_request"] as? UInt64 ?? 0
        let reads = lock.withLock { () -> Int in
            reviewReads[review, default: 0] += 1
            return reviewReads[review] ?? 1
        }
        var entries: [[String: Any]] = [
            Self.entry("\(review)-prompt", requested, ["kind": "user",
                                                       "text": "Review pull request #\(pr) at its head."]),
            Self.entry("\(review)-step", requested + 5_000, ["kind": "step", "tool": "bash", "status": "ok",
                                                             "intent": "Running cargo test",
                                                             "detail": "412 passed, 0 failed"]),
            Self.entry("\(review)-reply", requested + 9_000, ["kind": "reply", "final": true,
                                                              "text": "Review #\(pr) fixture conversation."]),
        ]
        if Self.reviewLateVerdict, fixture["finished_ms"] is UInt64, reads > 1 {
            entries.append(Self.entry("\(review)-verdict", requested + 12_000, ["kind": "reply", "final": true,
                                                                                "text": "Review #\(pr) final verdict."]))
        }
        let result: [String: Any] = [
            "type": "agent_transcript",
            "agent": "herdr-app",
            "pane_id": ChatMockTransport.paneID,
            // As herdr: a review's page carries its run as the session (the client checks it).
            "session_id": review,
            "entries": entries,
            "before": NSNull(),
            "after": "a1",
            "working": NSNull(),
            "pending_ask": NSNull(),
            "model": ["provider": "fixture", "id": "fixture-review-model", "thinking_level": "medium"],
        ]
        return Self.encode(id: id, result: result)
    }

    // MARK: CI checks

    /// `HERDR_CHAT_UX_CI_CHECKS=1`: owner-only CI summaries matching `herdr#748`, ordered
    /// active first then finished: one running PR check with live jobs, one finished failed PR.
    private var ciChecks: [[String: Any]]? {
        guard audience == .owner,
              UITestConfig.environment["HERDR_CHAT_UX_CI_CHECKS"] == "1" || Self.chatBoard else { return nil }
        let now = Self.launchMs
        func job(_ name: String, status: String, conclusion: String? = nil,
                 startedAgo: UInt64? = nil, completedAgo: UInt64? = nil,
                 url: String? = nil, detail: String? = nil) -> [String: Any] {
            var dict: [String: Any] = ["name": name, "status": status]
            if let conclusion { dict["conclusion"] = conclusion }
            if let startedAgo { dict["started_ms"] = now - startedAgo }
            if let completedAgo { dict["completed_ms"] = now - completedAgo }
            if let url { dict["url"] = url }
            if let detail { dict["detail"] = detail }
            return dict
        }
        return [
            [
                "id": "pr:fixture/herdr#748",
                "kind": "pull_request",
                "repo": "fixture/herdr",
                "pull_request": UInt64(748),
                "title": "Add agent transcript CI check summaries",
                "branch": "feat/ci-panel",
                "head_sha": "a1b2c3d4e5f6",
                "pr_state": "open",
                "url": "https://github.com/fixture/herdr/pull/748",
                "status": "running",
                "passed": 2,
                "failed": 0,
                "running": 1,
                "skipped": 0,
                "total": 3,
                "updated_ms": now - 65_000,
                "fetched_ms": now - 5_000,
                "rate_limited": false,
                "jobs": [
                    job("cargo test (linux)", status: "running", startedAgo: 65_000,
                        url: "https://github.com/fixture/herdr/actions/runs/1001/job/2001",
                        detail: "Running api::transcript::ci tests"),
                    job("clippy", status: "passed", conclusion: "success",
                        startedAgo: 90_000, completedAgo: 55_000,
                        url: "https://github.com/fixture/herdr/actions/runs/1001/job/2002"),
                    job("schema-check", status: "passed", conclusion: "success",
                        startedAgo: 90_000, completedAgo: 70_000,
                        url: "https://github.com/fixture/herdr/actions/runs/1001/job/2003"),
                ],
            ],
            [
                "id": "pr:fixture/herdrup#1160",
                "kind": "pull_request",
                "repo": "fixture/herdrup",
                "pull_request": UInt64(1160),
                "title": "ChatView CI checks panel",
                "branch": "feat/chat-ci-checks",
                "head_sha": "d0b95a2e1111",
                "pr_state": "open",
                "url": "https://github.com/fixture/herdrup/pull/1160",
                "status": "failed",
                "passed": 1,
                "failed": 1,
                "running": 0,
                "skipped": 0,
                "total": 2,
                "updated_ms": now - 300_000,
                "fetched_ms": now - 250_000,
                "rate_limited": false,
                "jobs": [
                    job("HerdrKit (Linux)", status: "failed", conclusion: "failure",
                        startedAgo: 360_000, completedAgo: 300_000,
                        url: "https://github.com/fixture/herdrup/actions/runs/1002/job/2004",
                        detail: "1 test failed in TranscriptCiCheckTests"),
                    job("Design tokens", status: "passed", conclusion: "success",
                        startedAgo: 360_000, completedAgo: 340_000,
                        url: "https://github.com/fixture/herdrup/actions/runs/1002/job/2005"),
                ],
            ],
        ]
    }

    /// `agent.answer`: records the choice; the next page shows it answered.
    func answer(id: String, params: [String: Any]) -> String {
        let option = params["option"] as? String ?? ""
        let ask = params["ask_id"] as? String ?? ""
        return lock.withLock {
            if let refusal = Self.answerRefusal {
                return Self.error(id: id, code: refusal, message: "mock refusal")
            }
            guard ask == askID, answered == nil else {
                return Self.error(id: id, code: "ask_not_pending", message: "no pending question with that id")
            }
            guard options.contains(option) else {
                return Self.error(id: id, code: "selection_mismatch", message: "not one of the options")
            }
            answered = option
            return Self.encode(id: id, result: ["type": "agent_answer", "status": "answered"])
        }
    }

    /// `agent.answer_form`: checks the values as herdr does and records omp's answers; the
    /// next page shows them.
    func answerForm(id: String, params: [String: Any]) -> String {
        let ask = params["ask_id"] as? String ?? ""
        let values = params["values"] as? [String: Any] ?? [:]
        return lock.withLock {
            if let refusal = ChatMockAskForm.refusal {
                let message = refusal == "ask_form_invalid" ? "form: that inbox is not an @lenscale.ai address" : "mock refusal"
                return Self.error(id: id, code: refusal, message: message)
            }
            guard ChatMockAskForm.enabled, ask == askID, !settled else {
                return Self.error(id: id, code: "ask_not_pending", message: "no pending question with that id")
            }
            switch ChatMockAskForm.answers(for: values) {
            case .failure(let refusal):
                return Self.error(id: id, code: refusal.code, message: refusal.message)
            case .success(let answers):
                formAnswers = answers
                return Self.encode(id: id, result: ["type": "ask_form_answered", "status": "answered", "answers": answers])
            }
        }
    }

    /// `agent.dismiss_ask`: Esc on omp's pending ask; the next page shows it cancelled.
    func dismissAsk(id: String, params: [String: Any]) -> String {
        let ask = params["ask_id"] as? String ?? ""
        return lock.withLock {
            if let refusal = Self.dismissRefusal {
                return Self.error(id: id, code: refusal, message: "mock refusal")
            }
            guard !settled else {
                return Self.error(id: id, code: "ask_not_pending", message: "no pending question")
            }
            guard ask == askID else {
                return Self.error(id: id, code: "ask_mismatch", message: "another question is pending")
            }
            dismissed = true
            return Self.encode(id: id, result: ["dismissed": true])
        }
    }

    /// The ask entry: omp's old single question, or (`ChatMockAskForm`) its HTML form.
    private func askEntry() -> [String: Any] {
        guard ChatMockAskForm.enabled else {
            var ask: [String: Any] = ["kind": "ask", "questions": [[
                "question": question, "options": options, "multi": false, "recommended": 0,
            ]]]
            if let answered { ask["answer"] = [answered] }
            if dismissed { ask["form_status"] = "cancelled" }
            return ask
        }
        var ask: [String: Any] = ["kind": "ask", "questions": ChatMockAskForm.questions, "form": ChatMockAskForm.form]
        if let formAnswers {
            ask["form_answer"] = formAnswers
            ask["form_status"] = "answered"
            ask["answer"] = formAnswers.map { "\($0["question"] ?? ""): \($0["answer"] ?? "")" }
        } else if dismissed {
            ask["form_status"] = "cancelled"
        } else if let status = ChatMockAskForm.endedStatus {
            ask["form_status"] = status
        }
        return ask
    }

    /// `agent.prompt` (owner): the agent submits the prompt and records it trimmed, as pi
    /// does, so the next page carries it as a new turn.
    func prompt(id: String, params: [String: Any]) -> String {
        let text = (params["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        lock.withLock { appended.append(.prompt(text: text, ms: Self.ms(Date()))) }
        return Self.encode(id: id, result: ["type": "agent_prompted", "delivery": "submitted"])
    }

    // MARK: The conversation

    /// Older filler turns first (so there is history to page in), then the mockup's turns,
    /// then what was appended since, in order. Also the indexes of the sent prompts' turns.
    private func buildTurns() -> (turns: [[[String: Any]]], sent: Set<Int>) {
        // `HERDR_MOCK_SIGNIN`: a chat that starts with the sign-in holds only what was sent.
        let startsEmpty = audience == .owner && ChatMockSignIn.enabled
        var turns: [[[String: Any]]] = (0..<(startsEmpty ? 0 : Self.fillerCount)).map { index in
            let n = index + 1
            let at = Self.fillerAt(n)
            return [
                Self.entry("f\(n)u", at, ["kind": "user", "text": "Synthetic question \(n): is check \(n) green?",
                                         "author": "owner"]),
                Self.entry("f\(n)s", at + 20_000, ["kind": "step", "tool": "bash", "intent": "Running check \(n)",
                                                   "status": "ok"]),
                Self.entry("f\(n)r", at + 60_000, ["kind": "reply", "text": "Check \(n) is green.", "final": true]),
                Self.entry("f\(n)e", at + 61_000, ["kind": "turn_end", "status": "done"]),
            ]
        }
        if audience == .owner, Self.longRun { turns += Self.longRunPieces() }
        if !startsEmpty { turns += audience == .owner ? ownerTurns() : guestTurns() }
        // `HERDR_MOCK_TOPICS_SUGGEST`: the agent's topic suggestions close its newest turn, in
        // their newest state (an `after` page re-sends that turn).
        if var last = turns.last, let lastMs = last.last?["ts_ms"] as? UInt64 {
            last += (audience == .owner ? TopicsMock.owner : TopicsMock.guest).suggestionEntries(after: lastMs)
            turns[turns.count - 1] = last
        }
        var sent = Set<Int>()
        for item in appended {
            switch item {
            case .work(let n):
                turns.append(Self.grownTurn(n))
            case .prompt(let text, let ms):
                turns.append([Self.entry("sent\(sent.count)u", ms, ["kind": "user", "text": text, "author": "owner"])])
                sent.insert(turns.count - 1)
            case .compacted(let ms):
                turns.append([Self.entry("compacted-1", ms, [
                    "kind": "summary",
                    "text": "Earlier messages were summarised",
                    "tokens_before": 163_000,
                    "tokens_after": 35_000,
                ])])
            }
        }
        if audience == .owner, let origins = Self.origins {
            turns = turns.map { turn in turn.map { Self.marked($0, origins: origins) } }
        }
        return (turns, sent)
    }

    /// The long run in 45 pieces of 20 steps, the first with its prompt: a page counts each as a
    /// turn, as herdr cuts a run that is too big for one page.
    private static func longRunPieces() -> [[[String: Any]]] {
        let at = fillerAt(fillerCount) + 600_000
        return (0..<45).map { piece in
            var entries = (0..<20).map { step in
                let n = piece * 20 + step + 1
                return entry("lr\(n)", at + UInt64(n) * 5_000, [
                    "kind": "step", "tool": "bash", "status": "ok", "intent": "Sweeping seed \(n)",
                ])
            }
            if piece == 0 {
                entries.insert(entry("lru", at, ["kind": "user", "text": "Sweep every seed.", "author": "owner"]), at: 0)
            }
            return entries
        }
    }

    /// Turn `n` of the work `growthPerRefresh` adds: a prompt, a thought, four steps and a
    /// reply in markdown (a list and a code block; every eighth also a mermaid diagram), timed
    /// a minute apart after launch.
    private static func grownTurn(_ n: Int) -> [[String: Any]] {
        let at = launchMs + UInt64(n) * 60_000
        var turn: [[String: Any]] = [
            entry("w\(n)u", at, ["kind": "user", "author": "owner",
                                 "text": "Run \(n): rebuild the shard, check the numbers and tell me what moved."]),
            entry("w\(n)t", at + 1_000, ["kind": "thinking",
                                          "text": "Rebuild first, then compare run \(n) against run \(max(n - 1, 0))."]),
        ]
        for step in 0..<4 {
            turn.append(entry("w\(n)s\(step)", at + 2_000 + UInt64(step) * 5_000, [
                "kind": "step", "tool": "bash", "status": "ok",
                "intent": ownerStepIntents[(n + step) % ownerStepIntents.count],
                "detail": "step \(step + 1) of run \(n)",
            ]))
        }
        var reply = """
            Run \(n) is done. What moved:

            - **Build**: \(40 + n % 17) s, down \(n % 5) s from run \(max(n - 1, 0)).
            - **Tests**: \(300 + n) passed, none failed.
            - The flaky resize case passed \(n % 3 + 1) times in a row.

            ```swift
            let run = Run(number: \(n), shards: \(n % 6 + 2))
            try await run.compare(with: .previous)
            ```
            """
        if n % 8 == 0 {
            reply += "\n\n```mermaid\ngraph TD\n  A[Run \(n)] --> B{Green?}\n  B -->|yes| C[Ship]\n  B -->|no| D[Retry]\n```"
        }
        turn.append(entry("w\(n)r", at + 25_000, ["kind": "reply", "final": true, "text": reply]))
        turn.append(entry("w\(n)e", at + 26_000, ["kind": "turn_end", "status": "done"]))
        return turn
    }

    /// `HERDR_MOCK_CHAT_ORIGINS` (owner): who started each turn, as a host with `turn_origin`
    /// reports it, for the Chat's up arrow (`chat-jump-previous-mine`). `some`: synthetic
    /// questions 38 and 40 and the CI question came from someone else (`origin: "other"`, as
    /// gitmoot's would) and 39 from a guest, so the newest page holds only the newest owner
    /// prompt; `none`: every prompt but the newest is someone else's. Unset: a host without
    /// turn origins (the ping does not advertise them).
    static var origins: String? { UITestConfig.environment["HERDR_MOCK_CHAT_ORIGINS"] }

    /// A user entry with the origin or author `origins` gives its turn; other entries as they are.
    private static func marked(_ entry: [String: Any], origins: String) -> [String: Any] {
        guard entry["kind"] as? String == "user", let id = entry["id"] as? String else { return entry }
        let turn = String(id.dropLast())
        var marked = entry
        switch origins {
        case "some":
            if ["f38", "f40", "o1"].contains(turn) { marked["origin"] = "other" }
            if turn == "f39" {
                marked["author"] = "guest"
                marked["author_name"] = "sam"
            }
        case "none":
            if turn != "o2", !turn.hasPrefix("sent") { marked["origin"] = "other" }
        default:
            break
        }
        return marked
    }

    private static let ownerStepIntents = [
        "Reading the scroll code in the terminal view", "Searching for the history cursor",
        "Reading the pane.history handler", "Writing the paging loop", "Running the unit tests",
        "Building the app for the simulator", "Running the scroll UI test", "Checking the gaps between pages",
    ]

    private func ownerTurns() -> [[[String: Any]]] {
        let ci = Self.today(14, 5)
        var first: [[String: Any]] = [
            Self.entry("o1u", ci, ["kind": "user", "text": "Is the herdr fork's CI running again?", "author": "owner"]),
            Self.entry("o1t", ci + 4_000, ["kind": "thinking",
                                           "text": "Check the Actions banner and the newest run, not the old queued one."]),
        ]
        for step in 0..<6 {
            first.append(Self.entry("o1s\(step)", ci + 10_000 + UInt64(step) * 20_000, [
                "kind": "step", "tool": "bash", "intent": ["Opening the fork's Actions page", "Reading the newest run",
                                                          "Checking each platform's job", "Finding the run from Oct 8",
                                                          "Cancelling the stuck run", "Confirming the queue is empty"][step],
                "status": "ok", "detail": "gh run list --limit 5",
            ]))
        }
        first.append(Self.entry("o1r", ci + 125_000, [
            "kind": "reply", "final": true,
            "text": "Yes. The first run since Oct 8 passed on **macOS, Windows, Linux and Nix**. I cancelled the stuck run from Oct 8, so nothing is queued now.",
        ]))
        first.append(Self.entry("o1e", ci + 126_000, ["kind": "turn_end", "status": "done"]))

        let mathAt = Self.today(15, 20)
        let math: [[String: Any]] = [
            Self.entry("om1u", mathAt, ["kind": "user", "author": "owner",
                                        "text": "What capacity factor do the two sites run at?"]),
            Self.entry("om1r", mathAt + 40_000, [
                "kind": "reply", "final": true,
                "text": """
                The capacity factor is the share of the year a site would need at full power to make what it made \
                (since $\\text{CF} = \\frac{\\text{equivalent hours}}{8{,}760} = \\frac{\\text{yearly MWh}}{\\text{MW} \\times 8{,}760}$):

                | Site | Capacity factor |
                |---|---|
                | Ridge | $\\frac{2{,}978}{8{,}760} \\approx 0.34$ |
                | Valley | $\\frac{2{,}190}{8{,}760} = 0.25$ |

                In full:

                $$
                \\text{CF} = \\frac{E_{\\text{year}}}{P_{\\text{rated}} \\times 8{,}760\\,\\text{h}}
                $$

                Prices stayed between $5 and $10 per MWh, and `$HOME` stayed untouched.
                """,
            ]),
            Self.entry("om1e", mathAt + 41_000, ["kind": "turn_end", "status": "done"]),
        ]

        let scroll = Self.today(16, 12)
        var second: [[String: Any]] = [
            Self.entry("o2u", scroll, ["kind": "user", "author": "owner",
                                       "text": "Scrolling up in a terminal stops too early. Keep loading, like Gram."]),
            Self.entry("o2t", scroll + 5_000, ["kind": "thinking",
                                               "text": "The phone only gets the last 1,000 rows; the server keeps far more, so the app has to page. Each page should follow its row while the pane keeps writing."]),
        ]
        // 112 steps over 38 minutes.
        for step in 0..<112 {
            var entry: [String: Any] = ["kind": "step", "tool": "bash", "status": "ok",
                                        "intent": Self.ownerStepIntents[step % Self.ownerStepIntents.count]]
            if audience == .owner { entry["detail"] = "step \(step + 1) of the synthetic run" }
            second.append(Self.entry("o2s\(step)", scroll + 10_000 + UInt64(step) * 20_250, entry))
        }
        let noteAt = scroll + 2_290_000
        second.append(Self.entry("o2n", noteAt, [
            "kind": "note", "source": "gitmoot", "title": "Review approved · herdr #305", "from": "herdr-kimi-review",
            "body": "Approved. The cursor follows its row and the pages meet without gaps.",
        ]))
        second.append(Self.entry("o2p", noteAt + 1_000, ["kind": "plan", "items": [
            ["text": "Page history on the server", "done": true],
            ["text": "Load it in the app as you scroll", "done": true],
            ["text": "Test it end to end", "done": true],
            ["text": "Merge and deploy", "done": false],
        ]]))
        second.append(Self.entry("o2r", noteAt + 2_000, [
            "kind": "reply", "final": false,
            "text": "Done. Scrolling up now keeps loading older output, **500 lines at a time**, back to the very start.\n\n- Tested on a real server: 3,661 older lines, no gaps, with live output arriving between pages.\n- The app part is in `#477`; the server part is `#305`.",
        ]))
        second.append(Self.entry(askID, noteAt + 3_000, askEntry()))
        if answered != nil || formAnswers != nil {
            second.append(Self.entry("o2after", noteAt + 9_000, [
                "kind": "reply", "final": false, "text": "Merging #305 and updating the servers.",
            ]))
            second.append(Self.entry("o2merge", noteAt + 10_000, [
                "kind": "step", "tool": "bash", "intent": "Merging #305", "status": "running",
            ]))
        }
        if Self.streamChartSeconds != nil {
            return Self.streamChartTurns(closed: streamChartDone)
        }
        if Self.simpleView {
            return Self.simpleViewMode == "long" ? Self.simpleViewLongTurns() : Self.simpleViewTurns()
        }
        if Self.jobTimeline {
            return Self.jobTimelineTurns()
        }
        if Self.guestMessages {
            return Self.guestMessagesOwnerTurns()
        }
        if Self.inlinePages {
            return [first, Self.inlinePagesTurn(at: Self.today(16, 10))]
        }
        if Self.imagesMode == "web" {
            return [first, Self.webImagesTurn(at: Self.today(16, 10))]
        }
        var result: [[[String: Any]]] = [first]
        if Self.math { result.append(math) }
        if Self.callouts { result.append(Self.calloutsTurn(at: Self.today(15, 30))) }
        if Self.visuals { result.append(Self.visualsTurn(at: Self.today(15, 35))) }
        if Self.images { result.append(Self.imagesTurn(at: Self.today(15, 45), author: "owner", authorName: nil)) }
        if Self.attachments { result += Self.attachmentsTurns(at: Self.today(15, 50)) }
        if Self.gitmoot { result.append(Self.gitmootTurn(at: Self.today(16, 0))) }
        if Self.chatBoard { result.append(Self.chatBoardTurn(at: Self.today(16, 5))) }
        result.append(second)
        return result
    }

    /// Invented 3-turn shop conversation for Simple View vs Show Details comparison shots.
    private static func simpleViewTurns() -> [[[String: Any]]] {
        let t1 = Self.today(15, 58)
        let turn1: [[String: Any]] = [
            Self.entry("sv1u", t1, [
                "kind": "user", "author": "owner",
                "text": "How did the shop do this month? Make me a short report.",
            ]),
            Self.entry("sv1t", t1 + 1_000, [
                "kind": "thinking",
                "text": "I will check December sales, compare with last year, and draft a short summary.",
            ]),
            Self.entry("sv1s1", t1 + 2_000, ["kind": "step", "tool": "edit", "intent": "Update report draft", "status": "ok", "detail": "reports/december.md"]),
            Self.entry("sv1s2", t1 + 4_000, ["kind": "step", "tool": "read", "intent": "Read December orders", "status": "ok", "detail": "data/orders-dec.csv"]),
            Self.entry("sv1s3", t1 + 6_000, ["kind": "step", "tool": "fetch", "intent": "Check seasonal benchmarks", "status": "ok", "detail": "https://example.test/retail"]),
            Self.entry("sv1s4", t1 + 8_000, ["kind": "step", "tool": "read", "intent": "Read November orders", "status": "ok", "detail": "data/orders-nov.csv"]),
            Self.entry("sv1s5", t1 + 10_000, ["kind": "step", "tool": "edit", "intent": "Add gift box totals", "status": "ok", "detail": "reports/december.md"]),
            Self.entry("sv1s6", t1 + 12_000, ["kind": "step", "tool": "fetch", "intent": "Check shipping rates", "status": "ok", "detail": "https://example.test/shipping"]),
            Self.entry("sv1s7", t1 + 14_000, ["kind": "step", "tool": "read", "intent": "Read stock sheet", "status": "ok", "detail": "data/stock.csv"]),
            Self.entry("sv1s8", t1 + 16_000, ["kind": "step", "tool": "edit", "intent": "Polish summary section", "status": "ok", "detail": "reports/december.md"]),
            Self.entry("sv1s9", t1 + 18_000, ["kind": "step", "tool": "read", "intent": "Read returns log", "status": "ok", "detail": "data/returns.csv"]),
            Self.entry("sv1r", t1 + 20_000, [
                "kind": "reply", "final": true,
                "text": "## December was your best month\n\nYou sold **39% more** than last December (€12,480 across 312 orders). Gift boxes brought in almost half of sales and sold out twice.",
            ]),
            Self.entry("sv1e", t1 + 21_000, ["kind": "turn_end", "status": "done"]),
        ]

        let t2 = Self.today(16, 4)
        let turn2: [[String: Any]] = [
            Self.entry("sv2u", t2, [
                "kind": "user", "author": "owner",
                "text": "Check stock levels and ask me before placing a box reorder.",
            ]),
            Self.entry("sv2s1", t2 + 2_000, ["kind": "step", "tool": "read", "intent": "Read warehouse counts", "status": "ok", "detail": "data/warehouse.csv"]),
            Self.entry("sv2s2", t2 + 8_000, ["kind": "step", "tool": "bash", "intent": "Check local stock cache", "status": "ok", "detail": "python3 scripts/check_stock.py"]),
            Self.entry("sv2s3", t2 + 16_000, ["kind": "step", "tool": "bash", "intent": "Sync supplier catalog", "status": "error", "detail": "exit 1: supplier timeout"]),
            Self.entry("sv2ask", t2 + 20_000, [
                "kind": "ask",
                "questions": [[
                    "id": "reorder",
                    "question": "Order 200 large gift boxes from the supplier?",
                    "options": ["Yes, order 200", "Wait until Monday"],
                    "multi": false,
                ]],
            ]),
            Self.entry("sv2e", t2 + 21_000, [
                "kind": "turn_end", "status": "error",
                "error": "Supplier sync failed before checkout",
            ]),
        ]

        let t3 = Self.today(16, 10)
        let turn3: [[String: Any]] = [
            Self.entry("sv3u", t3, [
                "kind": "user", "author": "owner",
                "text": "Try the supplier check again now.",
            ]),
            Self.entry("sv3s1", t3 + 2_000, [
                "kind": "step", "tool": "bash",
                "intent": "Run supplier stock check",
                "status": "running",
                "detail": "python3 scripts/sync_stock.py",
            ]),
        ]
        return [turn1, turn2, turn3]
    }

    private static func simpleViewLongTurns() -> [[[String: Any]]] {
        let t1 = Self.today(16, 20)
        var turn: [[String: Any]] = [
            Self.entry("svlu", t1, [
                "kind": "user", "author": "owner",
                "text": "Run the full release checklist and ask me to approve deploying 1.4.",
            ]),
            Self.entry("svlt", t1 + 500, [
                "kind": "thinking",
                "text": "I will verify all modules, run tests, check configs, and prepare the release.",
            ]),
        ]
        let tools = ["read", "edit", "bash", "fetch"]
        for i in 1...24 {
            let tool = tools[(i - 1) % tools.count]
            turn.append(Self.entry("svls\(i)", t1 + UInt64(i * 1_000), [
                "kind": "step",
                "tool": tool,
                "intent": "Checklist step \(i)",
                "status": "ok",
                "detail": "module_\(i).swift",
            ]))
        }
        turn.append(Self.entry("svlr", t1 + 26_000, [
            "kind": "reply", "final": true,
            "text": "## Release 1.4 is ready\n\nAll 24 release checks passed with zero regressions.",
        ]))
        turn.append(Self.entry("svlask", t1 + 27_000, [
            "kind": "ask",
            "questions": [[
                "id": "deploy",
                "question": "Approve deploying release 1.4 to production?",
                "options": ["Approve", "Not yet"],
                "multi": false,
            ]],
        ]))
        turn.append(Self.entry("svle", t1 + 28_000, ["kind": "turn_end", "status": "done"]))
        return [turn]
    }

    private static func streamChartTurns(closed: Bool) -> [[[String: Any]]] {
        let t1 = Self.today(16, 15)
        let body = """
        Here are the December sales by week:

        :::chart Weekly sales
        type: line; unit: EUR
        | Week | Sales |
        | --- | --- |
        | W1 | 2400 |
        | W2 | 3100 |
        | W3 | 2900 |
        | W4 | 4080 |
        """ + (closed ? "\n:::\n\nWeek 4 finished highest at 4,080 EUR." : "")
        var turn: [[String: Any]] = [
            Self.entry("sc1u", t1, [
                "kind": "user", "author": "owner",
                "text": "Chart weekly December sales.",
            ]),
            Self.entry("sc1r", t1 + 2_000, [
                "kind": "reply", "final": closed,
                "text": body,
            ]),
        ]
        if closed {
            turn.append(Self.entry("sc1e", t1 + 5_000, ["kind": "turn_end", "status": "done"]))
        }
        return [turn]
    }

    private static func attachmentsTurns(at ts: UInt64) -> [[[String: Any]]] {
        let onePrompt = GramAttachmentPrompt.text(
            "Single capture from the HUD pass.",
            delivered: [
                GramAttachmentPrompt.Delivered(name: "single-hud-capture.png", isImage: true, messageID: "gram-att-single"),
            ]
        )
        let twoPrompt = GramAttachmentPrompt.text(
            "Check these two captures — the minimap overlaps the inventory button and panning drops frames.",
            delivered: [
                GramAttachmentPrompt.Delivered(name: "world-hud-overlap.png", isImage: true, messageID: "gram-att-hud"),
                GramAttachmentPrompt.Delivered(name: "fast-pan-frame-drop.png", isImage: true, messageID: "gram-att-perf"),
            ]
        )
        let fivePrompt = GramAttachmentPrompt.text(
            "Here is the frame trace, HUD notes, and 3 captures from the sunset pass.",
            delivered: [
                GramAttachmentPrompt.Delivered(name: "village-pass.png", isImage: true, messageID: "gram-att-hud2"),
                GramAttachmentPrompt.Delivered(name: "frame-timing.png", isImage: true, messageID: "gram-att-perf2"),
                GramAttachmentPrompt.Delivered(name: "water-shader.png", isImage: true, messageID: "gram-att-water"),
                GramAttachmentPrompt.Delivered(name: "frame-trace.json", isImage: false, messageID: "gram-att-trace"),
                GramAttachmentPrompt.Delivered(name: "hud-notes.md", isImage: false, messageID: "gram-att-notes"),
            ]
        )
        let first: [[String: Any]] = [
            Self.entry("att2u", ts, ["kind": "user", "author": "owner", "text": twoPrompt]),
            Self.entry("att2r", ts + 20_000, [
                "kind": "reply", "final": true,
                "text": "Got both captures — the minimap overlaps the Inventory button at 1280×800, and chunk rebuilds spike to 48.6 ms during fast pans.",
            ]),
            Self.entry("att2e", ts + 21_000, ["kind": "turn_end", "status": "done"]),
        ]
        let second: [[String: Any]] = [
            Self.entry("att5u", ts + 60_000, ["kind": "user", "author": "owner", "text": fivePrompt]),
            Self.entry("att5r", ts + 80_000, [
                "kind": "reply", "final": true,
                "text": "Loaded all 5 attachments from the sunset pass. I'll profile `frame-trace.json` next.",
            ]),
            Self.entry("att5e", ts + 81_000, ["kind": "turn_end", "status": "done"]),
        ]
        let third: [[String: Any]] = [
            Self.entry("att1u", ts + 120_000, ["kind": "user", "author": "owner", "text": onePrompt]),
            Self.entry("att1r", ts + 140_000, [
                "kind": "reply", "final": true,
                "text": "Checked the single HUD capture.",
            ]),
            Self.entry("att1e", ts + 141_000, ["kind": "turn_end", "status": "done"]),
        ]
        return [first, second, third]
    }

    private static func gitmootTurn(at ts: UInt64) -> [[String: Any]] {
        let singleBody = """
        gitmoot reply event for org-reply:herdr-app: New inbox activity; message 702409 [message] thread 701636 from fleetup; gitmoot message show 702409: FLEETUP: Both are rolled to 0.9.5-preview.2026-12-20-791967ab6da0 by live handoff, with no restart.

        Message ID: 702409.
        """
        let multiBody = """
        gitmoot reply event for org-reply:herdr-app: New inbox activity; gitmoot message inbox. 3 messages: 702409, 702411, 702424. message 702409 [message] thread 701636 from fleetup; gitmoot message show 702409: FLEETUP: Both are rolled to 0.9.5-preview.2026-12-20-791967ab6da0 by live handoff... message 702411 [message] thread 702411 from herdrup-ci; gitmoot message show 702411: herdrup-ci: profiled iphone-app (the critical path, ~31 min) from its xcresult...

        Message IDs: 702409, 702411, 702424. Read with `gitmoot message show 702409`, `gitmoot message show 702411`, `gitmoot message show 702424`.
        """
        return [
            Self.entry("gm1u", ts, [
                "kind": "user", "author": "owner",
                "text": "Check whether fleetup finished the live handoff and whether herdrup-ci sent the iPhone test timing breakdown.",
            ]),
            Self.entry("gm1n1", ts + 10_000, [
                "kind": "note",
                "source": "gitmoot",
                "title": "gitmoot reply event for org-reply:herdr-app",
                "body": singleBody,
                "message_ids": ["702409"],
            ]),
            Self.entry("gm1n2", ts + 15_000, [
                "kind": "note",
                "source": "gitmoot",
                "title": "gitmoot reply event for org-reply:herdr-app",
                "body": multiBody,
                "message_ids": ["702409", "702411", "702424"],
            ]),
            Self.entry("gm1r", ts + 25_000, [
                "kind": "reply", "final": true,
                "text": "Both hosts are rolled to `791967ab6da0` with zero restarts, and herdrup-ci isolated 20.2 min of iPhone launch overhead in `#702411`.",
            ]),
            Self.entry("gm1e", ts + 26_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    /// `HERDR_MOCK_CHAT_BOARD=1`: invented agent messages, an inline answer, a standalone sent
    /// message, three neighbouring quiet updates, and a finished and a failed background job for
    /// simulator screenshots (designs A1 & S1).
    private static func chatBoardTurn(at ts: UInt64) -> [[String: Any]] {
        let incomingBody = """
        gitmoot reply event for org-reply:herdr-app: New inbox activity; message 901001 [message] thread 901001 from isim; gitmoot message show 901001: Can we ship the updated chat board layout once the simulator pictures look clean and every check is green…. message 901002 [message] thread 901002 from jarvis; gitmoot message show 901002: Reminder: keep every card neutral with no status tint.
        """
        let quietOne = """
        gitmoot reply event for org-reply:herdr-app: message 901010 [message, no answer needed] thread 901010 from herdrup-ci; gitmoot message show 901010: Build cache warmed for iOS simulator shard 2.
        """
        let quietTwo = """
        gitmoot reply event for org-reply:herdr-app: message 901011 [notification] thread 901011 from @system; gitmoot message show 901011: Nightly token check passed.
        """
        let quietThree = """
        gitmoot reply event for org-reply:herdr-app: message 901012 [message, no answer needed] thread 901012 from isim; gitmoot message show 901012: Notes synced to the shared board.
        """
        /// A message from one of the agent's helpers, as omp writes it to the agent.
        func helper(_ id: String, _ after: UInt64, from name: String, _ text: String) -> [String: Any] {
            Self.entry(id, ts + after, [
                "kind": "note", "source": "other",
                "title": "Incoming IRC message from agent `\(name)`:",
                "body": "\(text)\n\nIf response expected, reply with `write agent://\(name)`.",
            ])
        }
        return [
            Self.entry("cb1u", ts, [
                "kind": "user", "author": "owner",
                "text": "Coordinate with the team and check the board status.",
            ]),
            Self.entry("cb1n1", ts + 5_000, [
                "kind": "note",
                "source": "gitmoot",
                "title": "gitmoot reply event for org-reply:herdr-app",
                "body": incomingBody,
                "message_ids": ["901001", "901002"],
            ]),
            Self.entry("cb1s1", ts + 12_000, [
                "kind": "step",
                "tool": "bash",
                "intent": "Reply to isim and update herdrup-ci",
                "status": "ok",
                "messages_sent": [
                    [
                        "id": "901020",
                        "to": "isim",
                        "reply_to": "901001",
                        "text": "Yes — the bubbles and status line are ready for screenshots.",
                        "text_truncated": false,
                    ],
                    [
                        "id": "901021",
                        "to": "herdrup-ci",
                        "text": "Queued the simulator pass after the current Mac job finishes.",
                        "text_truncated": false,
                    ],
                ],
            ]),
            Self.entry("cb1q1", ts + 18_000, [
                "kind": "note", "source": "gitmoot",
                "title": "gitmoot reply event for org-reply:herdr-app",
                "body": quietOne, "message_ids": ["901010"],
            ]),
            Self.entry("cb1q2", ts + 19_000, [
                "kind": "note", "source": "gitmoot",
                "title": "gitmoot reply event for org-reply:herdr-app",
                "body": quietTwo, "message_ids": ["901011"],
            ]),
            Self.entry("cb1q3", ts + 20_000, [
                "kind": "note", "source": "gitmoot",
                "title": "gitmoot reply event for org-reply:herdr-app",
                "body": quietThree, "message_ids": ["901012"],
            ]),
            Self.entry("cb1j1", ts + 21_000, [
                "kind": "note", "source": "async_result",
                "title": "Background job board-shots (make shots) has completed.",
                "body": "Resume your work using the result below.\nexit 0\nSaved 4 pictures.\nOutput: proc://board-shots/streams/0",
            ]),
            Self.entry("cb1j2", ts + 21_500, [
                "kind": "note", "source": "async_result",
                "title": "Background job ios-tests (swift test) has completed.",
                "body": "Resume your work using the result below.\nExecuted 21 tests, with 1 failure\n[took 41.2s]\n[exit code 1]",
            ]),
            Self.entry("cb1j3", ts + 21_700, [
                "kind": "note", "source": "async_result",
                "title": "Background job watch-build (make watch) has completed.",
                "body": "Resume your work using the result below.\nThe build is up.\n[took 12.4s]",
            ]),
            helper("cb1h1", 21_800, from: "MermaidRender",
                   "The diagram is drawn: 4 boxes, 3 arrows. It fits a phone without scrolling."),
            helper("cb1h2", 21_850, from: "AppHeadReview",
                   "Half way. The rows keep their place when a message opens.\n\nStill to read: the search."),
            helper("cb1h3", 21_900, from: "AppHeadReview",
                   "The search is fine too. One thing to decide: **3 or 4 lines** before a message is cut. I took 4."),
            Self.entry("cb1l", ts + 21_950, [
                "kind": "note", "source": "other",
                "title": "Late LSP diagnostics arrived after the edit returned:",
                "body": "Diagnostics for `ChatView.swift`:\nno problems",
            ]),
            Self.entry("cb1p", ts + 22_000, [
                "kind": "plan",
                "items": [
                    ["text": "Invite two testers", "done": true, "status": "completed", "phase": "First steps"],
                    ["text": "Port agent message bubbles and mascots", "done": true, "status": "completed", "phase": "Chat design"],
                    ["text": "Name every job after its work", "done": true, "status": "completed", "phase": "Chat design"],
                    ["text": "Move status cards behind the status line", "done": false, "status": "in_progress", "phase": "Chat design"],
                    ["text": "Capture iPhone and iPad simulator screenshots", "done": false, "status": "pending", "phase": "Chat design"],
                    ["text": "Write the store text", "done": true, "status": "completed", "phase": "Release"],
                    ["text": "Send the build to Apple", "done": false, "status": "pending", "phase": "Release"],
                    ["text": "Pictures for the post", "done": false, "status": "blocked", "phase": "Release", "blocker": "Store approval"],
                ],
            ]),
            Self.entry("cb1r", ts + 25_000, [
                "kind": "reply", "final": true,
                "text": "Replied to `isim`, notified `herdrup-ci`, and folded the three quiet updates below.",
            ]),
            Self.entry("cb1e", ts + 26_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    /// Invented conversation for job timelines: an ended 3-report timeline, a 14-report folded
    /// timeline, and a running 4-report timeline at the end (`HERDR_MOCK_JOB_TIMELINE=1`).
    private static func jobTimelineTurns() -> [[[String: Any]]] {
        let minMs: UInt64 = 60_000
        let t1 = Self.today(16, 0)
        let cmd1 = "/usr/local/bin/fleet-job auto -- cargo test parser-suite"
        let turn1: [[String: Any]] = [
            Self.entry("jt1u", t1, [
                "kind": "user", "author": "owner",
                "text": "Can you check the new parser and run the full suite?",
            ]),
            Self.entry("jt1s", t1 + 1 * minMs, [
                "kind": "step", "tool": "bash",
                "intent": "Running parser checks", "status": "ok",
                "detail": "cd /work\n\(cmd1)\necho done",
            ]),
            Self.entry("jt1r1", t1 + 3 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job parser-1 (( \(cmd1)…",
                "body": "Compiled parser crate\nStarting 90 checks",
            ]),
            Self.entry("jt1w1", t1 + 5 * minMs, [
                "kind": "step", "tool": "wait",
                "intent": "Waiting for parser checks", "status": "ok",
            ]),
            Self.entry("jt1r2", t1 + 8 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job parser-1 (( \(cmd1)…",
                "body": "48 of 90 checks passed",
            ]),
            Self.entry("jt1r3", t1 + 12 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job parser-1 (( \(cmd1)…",
                "body": "90 of 90 checks passed",
            ]),
            Self.entry("jt1end", t1 + 15 * minMs, [
                "kind": "note", "source": "async_result",
                "title": "Background job parser-1 (( \(cmd1)…",
                "body": "Resume your work using the result below.\nAll 90 parser checks passed.\n[exit code 0]",
                "job_statuses": ["completed"],
            ]),
            Self.entry("jt1reply", t1 + 16 * minMs, [
                "kind": "reply", "final": true,
                "text": "All 90 parser checks passed. Running the full suite next.",
            ]),
            Self.entry("jt1e", t1 + 16 * minMs + 1_000, ["kind": "turn_end", "status": "done"]),
        ]

        let t2 = Self.today(16, 18)
        let cmd2 = "/usr/local/bin/fleet-job auto -- swift test --parallel"
        var turn2: [[String: Any]] = [
            Self.entry("jt2s", t2, [
                "kind": "step", "tool": "bash",
                "intent": "Checking full test suite", "status": "ok",
                "detail": "cd /work\n\(cmd2)\necho done",
            ]),
        ]
        for i in 1...14 {
            let passed = i * 20
            let suffix = i == 14 ? " across all packages cleanly" : ""
            turn2.append(Self.entry("jt2r\(i)", t2 + UInt64(i) * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job suite-14 (( \(cmd2)…",
                "body": "Batch \(i) of 14\n\(passed) of 280 tests passed\(suffix)",
            ]))
        }
        turn2.append(Self.entry("jt2end", t2 + 15 * minMs, [
            "kind": "note", "source": "async_result",
            "title": "Background job suite-14 (( \(cmd2)…",
            "body": "Resume your work using the result below.\n280 of 280 tests passed.\n[exit code 0]",
            "job_statuses": ["completed"],
        ]))
        turn2.append(Self.entry("jt2reply", t2 + 16 * minMs, [
            "kind": "reply", "final": true,
            "text": "The full suite is green. Starting the release archive build now.",
        ]))
        turn2.append(Self.entry("jt2e", t2 + 16 * minMs + 1_000, ["kind": "turn_end", "status": "done"]))

        let t3 = Self.today(16, 36)
        let cmd3 = "/usr/local/bin/fleet-job auto -- make release-archive"
        let turn3: [[String: Any]] = [
            Self.entry("jt3s", t3, [
                "kind": "step", "tool": "bash",
                "intent": "Building release archive", "status": "ok",
                "detail": "cd /work\n\(cmd3)\necho done",
            ]),
            Self.entry("jt3r1", t3 + 2 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job archive-4 (( \(cmd3)…",
                "body": "Resolved package graph",
            ]),
            Self.entry("jt3r2", t3 + 3 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job archive-4 (( \(cmd3)…",
                "body": "Compiled 64 of 128 modules",
            ]),
            Self.entry("jt3r3", t3 + 4 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job archive-4 (( \(cmd3)…",
                "body": "Compiled 112 of 128 modules",
            ]),
            Self.entry("jt3r4", t3 + 6 * minMs, [
                "kind": "note", "source": "other",
                "title": "Background job archive-4 (( \(cmd3)…",
                "body": "Linking archive binary for release bundle",
            ]),
        ]

        return [turn1, turn2, turn3]
    }

    private static func calloutsTurn(at ts: UInt64) -> [[String: Any]] {
        [
            Self.entry("oc1u", ts, ["kind": "user", "author": "owner",
                                    "text": "Can every agent sleep when its pane is hidden?"]),
            Self.entry("oc1r", ts + 30_000, [
                "kind": "reply", "final": true,
                "text": """
                Short answer: not yet.

                :::warning Only some agents can sleep at first
                An agent only reports it can sleep once its integration restarts.
                :::

                :::tip
                Restart the integrations in this order:

                1. `herdr integration install pi`
                2. `herdr integration install claude`

                ```sh
                herdr server reload-agent-manifests
                ```
                :::

                :::details Why the order matters
                The second install reads the manifest the first one wrote.
                :::

                ::::tabs
                :::tab Linux
                Sleep is on by default.
                :::
                :::tab macOS
                Sleep needs **Full Disk Access**.
                :::
                ::::
                """,
            ]),
            Self.entry("oc1e", ts + 31_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    private static func inlinePagesTurn(at ts: UInt64) -> [[String: Any]] {
        [
            Self.entry("ip1u", ts, [
                "kind": "user", "author": "owner",
                "text": "Put together the shop preview, order planner and opening hours pages.",
            ]),
            Self.entry("ip1r", ts + 15_000, [
                "kind": "reply", "final": true,
                "text": """
                The pages are ready to try:

                - [Opening hours](site/hours.html)
                - [Order planner](site/planner.html)
                - [Shop preview](site/shop.html)
                """,
            ]),
            Self.entry("ip1e", ts + 16_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    private static func visualsTurn(at ts: UInt64) -> [[String: Any]] {
        let sixtyRows = (1...60).map { day in
            let v = 18.0 + sin(Double(day) * 0.25) * 6.0 + Double(day) * 0.18
            return "| D\(day) | \(String(format: "%.1f", v)) |"
        }.joined(separator: "\n")

        return [
            Self.entry("ov1u", ts, ["kind": "user", "author": "owner",
                                    "text": "How did the studio shop do this month?"]),
            Self.entry("ov1r", ts + 30_000, [
                "kind": "reply", "final": true,
                "text": """
                December was your best month. You sold 39% more than last December.

                :::chart Sales per month
                type: line; unit: thousand euros; highlight: Dec
                | Month | 2026 | 2025 |
                |---|---:|---:|
                | Jan | 5.2 | 4.1 |
                | Feb | 5.8 | 4.4 |
                | Mar | 6.1 | 4.9 |
                | Apr | 6.6 | 5.0 |
                | May | 6.9 | 5.6 |
                | Jun | 7.4 | 5.9 |
                | Jul | 7.1 | 5.7 |
                | Aug | 8.0 | 6.2 |
                | Sep | 7.4 | 6.1 |
                | Oct | 9.1 | 7.0 |
                | Nov | 10.6 | 8.2 |
                | Dec | 12.5 | 9.0 |
                :::

                :::stats
                - €12,480 · Sales in December
                - 312 · Orders
                - 4.2s → 1.1s · Home load
                - 98.4% · On-time dispatch
                - 0 · Refund disputes
                :::

                :::chart Sunday is the busiest day
                type: bars; unit: orders
                | Day | Orders |
                |---|---:|
                | Mon | 31 |
                | Tue | 28 |
                | Wed | 34 |
                | Thu | 38 |
                | Fri | 41 |
                | Sat | 52 |
                | Sun | 88 |
                :::

                :::chart Quarterly revenue mix
                type: stacked; unit: thousand euros
                | Quarter | Boxes | Candles | Mugs |
                |---|---:|---:|---:|
                | Q1 | 8.2 | 3.1 | 1.9 |
                | Q2 | 9.4 | 3.6 | 2.1 |
                | Q3 | 10.1 | 4.0 | 2.4 |
                | Q4 | 14.8 | 5.2 | 3.1 |
                :::

                :::chart Gift boxes sell best
                type: ranking; unit: euros
                | Product | Sales |
                |---|---:|
                | Gift box, large | €4,320 |
                | Gift box, small | €1,775 |
                | Candle set | €1,600 |
                | Ceramic mug | €1,044 |
                :::

                :::chart Half the orders come from Instagram
                type: parts; note: Where 312 orders came from
                | Channel | Orders |
                |---|---:|
                | Instagram | 156 |
                | Google | 75 |
                | Friends | 50 |
                | Market stand | 31 |
                :::

                :::chart Every page opens faster now
                type: change; unit: seconds
                | Page | Before | Now |
                |---|---:|---:|
                | Home | 4.2 | 1.1 |
                | Product | 5.6 | 1.6 |
                | Cart | 3.8 | 0.9 |
                | Checkout | 6.4 | 1.8 |
                :::

                :::chart Ready before Valentine's Day
                type: timeline; highlight: Order material
                | Task | Start | End |
                |---|---|---|
                | Design the box | 4 Jan 2027 | 16 Jan 2027 |
                | Order material | 12 Jan 2027 | 24 Jan 2027 |
                | Make 200 boxes | 24 Jan 2027 | 7 Feb 2027 |
                | Photos and page | 1 Feb 2027 | 10 Feb 2027 |
                | On sale | 11 Feb 2027 | |
                :::

                :::chart Orders by day and time
                type: heatmap; unit: darker is quiet, brighter is busy
                | Day | 8:00 | 10:00 | 12:00 | 14:00 | 16:00 | 18:00 | 20:00 | 22:00 |
                |---|---:|---:|---:|---:|---:|---:|---:|---:|
                | Mon | 1 | 2 | 3 | 2 | 2 | 5 | 6 | 2 |
                | Tue | 1 | 2 | 3 | 2 | 2 | 4 | 5 | 2 |
                | Wed | 1 | 2 | 3 | 3 | 3 | 6 | 6 | 2 |
                | Thu | 1 | 2 | 4 | 3 | 3 | 6 | 7 | 2 |
                | Fri | 2 | 2 | 4 | 3 | 3 | 7 | 8 | 2 |
                | Sat | 2 | 3 | 5 | 4 | 4 | 9 | 10 | 3 |
                | Sun | 3 | 5 | 8 | 6 | 6 | 14 | 16 | 5 |
                :::

                :::chart Price vs units sold
                type: scatter; highlight: Gift box
                | Item | Price | Sold |
                |---|---:|---:|
                | Ceramic mug | 18 | 58 |
                | Candle set | 25 | 64 |
                | Gift box | 45 | 96 |
                | Linen wrap | 12 | 41 |
                | Vase | 38 | 29 |
                | Tray | 32 | 47 |
                :::

                :::chart Hostile long labels
                type: bars; unit: euros
                | Item | Revenue |
                |---|---:|
                | Handcrafted stoneware ceramic gift box with seasonal lavender candle | €4,320 |
                | Small studio ceramic espresso cup set with handmade linen coasters | €1,775 |
                | Winter solstice beeswax taper bundle | €980 |
                :::

                :::chart Hostile all zeros
                type: bars; unit: errors
                | Day | Errors |
                |---|---:|
                | Mon | 0 |
                | Tue | 0 |
                | Wed | 0 |
                | Thu | 0 |
                :::

                :::chart Hostile single row
                type: bars; unit: orders
                | Day | Orders |
                |---|---:|
                | Today | 42 |
                :::

                :::chart Hostile 60 rows
                type: line; unit: orders
                | Day | Orders |
                |---|---:|
                \(sixtyRows)
                :::

                :::chart Hostile negatives
                type: bars; unit: %
                | Month | Change |
                |---|---:|
                | Aug | -6.4% |
                | Sep | -2.1% |
                | Oct | 3.5% |
                | Nov | 7.8% |
                | Dec | 14.2% |
                :::

                :::chart Hostile gaps
                type: line; unit: visits
                | Month | Visits |
                |---|---:|
                | Jul | 120 |
                | Aug | 145 |
                | Sep | - |
                | Oct | n/a |
                | Nov | 168 |
                | Dec | 210 |
                :::

                :::steps Launch checklist
                - ✓ Inventory counted
                - ✗ Gift ribbon restock delayed
                - ○ Send Sunday evening email
                :::

                :::tree Report files
                - report/
                  - december-2026.pdf
                  - orders.csv
                - summary.txt
                :::
                """,
            ]),
            Self.entry("ov1e", ts + 31_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    private static func imagesTurn(at ts: UInt64, author: String, authorName: String?) -> [[String: Any]] {
        var userFields: [String: Any] = [
            "kind": "user", "author": author,
            "text": "Share the benchmark visuals from the last run.",
        ]
        if let authorName { userFields["author_name"] = authorName }
        return [
            Self.entry("img1u", ts, userFields),
            Self.entry("img1r", ts + 30_000, [
                "kind": "reply", "final": true,
                "text": """
                Here are the latest benchmark visuals:

                ![Latency chart](/tmp/mock-chart.png)

                <img src="/tmp/mock-diagram.gif" alt="Animated flow" />

                ![Deleted screenshot](/tmp/mock-missing.png)

                ```markdown
                ![Inside code fence](/tmp/mock-in-code.png)
                ```
                """,
            ]),
            Self.entry("img1e", ts + 31_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    /// `HERDR_MOCK_CHAT_IMAGES=web`: a picture far above the chat's end, one in a link at its end
    /// and one at a refused address. `MockWebImageURLProtocol` answers for the site.
    private static func webImagesTurn(at ts: UInt64) -> [[String: Any]] {
        let lines = (1...60).map { "Sample \($0) finished in time." }.joined(separator: "\n\n")
        return [
            Self.entry("web1u", ts, [
                "kind": "user", "author": "owner",
                "text": "Show me the charts from the status page.",
            ]),
            Self.entry("web1r", ts + 30_000, [
                "kind": "reply", "final": true,
                "text": """
                ![First chart](https://images.example.com/first.png)

                \(lines)

                [![Latest chart](https://images.example.com/latest.png)](https://status.example.com/latest)

                ![Office chart](https://charts.internal/office.png)
                """,
            ]),
            Self.entry("web1e", ts + 31_000, ["kind": "turn_end", "status": "done"]),
        ]
    }

    /// Invented conversation for UI tests and screenshots of guest messages (design option 1)
    /// from the owner's view: owner prompt on the right, long folded MCP guest prompt on the
    /// left (matches `ShareLinkMock` `"Nike"` -> `"Claude"`), short HerdrUp guest prompt, and
    /// an older-server legacy MCP prefix with an unknown app name (`"via AI app"`).
    private static func guestMessagesOwnerTurns() -> [[[String: Any]]] {
        let t1 = Self.today(12, 10)
        let t2 = Self.today(12, 16)
        let t3 = Self.today(12, 21)
        let t4 = Self.today(12, 24)
        let longBody = """
        Quick check on the quality bar before we show the new connect page publicly.

        Please don't release anything that isn't solid on security and speed. The experience comes first.

        1. Setting it up feels effortless: one link, no terminal.
        2. Every error says what to do next.
        3. It works just as well on a phone.

        Send me the page when it's ready to test.
        """
        return [
            [
                Self.entry("gm1u", t1, ["kind": "user", "author": "owner",
                                        "text": "Check the new connect page on a phone."]),
                Self.entry("gm1s1", t1 + 5_000, ["kind": "step", "tool": "bash", "intent": "Running layout check", "status": "ok"]),
                Self.entry("gm1r", t1 + 30_000, ["kind": "reply", "final": true,
                                                 "text": "It works on iPhone. One label was cut off, and I fixed it."]),
                Self.entry("gm1e", t1 + 31_000, ["kind": "turn_end", "status": "done"]),
            ],
            [
                Self.entry("gm2u", t2, ["kind": "user", "author": "guest", "author_name": "Nike",
                                        "author_via": "mcp", "text": longBody]),
                Self.entry("gm2s1", t2 + 4_000, ["kind": "step", "tool": "read", "intent": "Checking error copy", "status": "ok"]),
                Self.entry("gm2r", t2 + 25_000, ["kind": "reply", "final": true,
                                                 "text": "Setup is one link now, with no terminal. Errors say what to do next."]),
                Self.entry("gm2e", t2 + 26_000, ["kind": "turn_end", "status": "done"]),
            ],
            [
                Self.entry("gm3u", t3, ["kind": "user", "author": "guest", "author_name": "Maya",
                                        "text": "Can you also check it on Android?"]),
                Self.entry("gm3r", t3 + 15_000, ["kind": "reply", "final": true,
                                                 "text": "Checked Android too; the link flow wraps cleanly."]),
                Self.entry("gm3e", t3 + 16_000, ["kind": "turn_end", "status": "done"]),
            ],
            [
                Self.entry("gm4u", t4, ["kind": "user", "author": "owner",
                                        "text": "Kira (via MCP): Did the QR code scan cleanly?"]),
                Self.entry("gm4r", t4 + 12_000, ["kind": "reply", "final": true,
                                                 "text": "Yes, scanned on the first try."]),
                Self.entry("gm4e", t4 + 13_000, ["kind": "turn_end", "status": "done"]),
            ],
        ]
    }

    /// Invented conversation for UI tests and screenshots of guest messages from a guest's view
    /// (`plotarmordev` on the right; owner on the left with name + time only; another guest on
    /// the left with `"via HerdrUp"` or `"via AI app"`).
    private static func guestMessagesGuestTurns() -> [[[String: Any]]] {
        let t1 = Self.today(12, 10)
        let t2 = Self.today(12, 16)
        let t3 = Self.today(12, 21)
        return [
            [
                Self.entry("gmg1u", t1, ["kind": "user", "author": "owner",
                                         "text": "Share the latest connect page draft here."]),
                Self.entry("gmg1r", t1 + 20_000, ["kind": "reply", "final": true,
                                                  "text": "Posted the latest build to staging."]),
                Self.entry("gmg1e", t1 + 21_000, ["kind": "turn_end", "status": "done"]),
            ],
            [
                Self.entry("gmg2u", t2, ["kind": "user", "author": "guest", "author_name": "plotarmordev",
                                         "text": "Looks good on my phone. Can we shorten the error hint?"]),
                Self.entry("gmg2r", t2 + 20_000, ["kind": "reply", "final": true,
                                                  "text": "Trimmed the hint to one sentence."]),
                Self.entry("gmg2e", t2 + 21_000, ["kind": "turn_end", "status": "done"]),
            ],
            [
                Self.entry("gmg3u", t3, ["kind": "user", "author": "guest", "author_name": "Noor",
                                         "author_via": "mcp",
                                         "text": "Also check the tablet width before we ship."]),
                Self.entry("gmg3r", t3 + 15_000, ["kind": "reply", "final": true,
                                                  "text": "Tablet width is capped at 560 pt and looks balanced."]),
                Self.entry("gmg3e", t3 + 16_000, ["kind": "turn_end", "status": "done"]),
            ],
        ]
    }

    private func guestTurns() -> [[[String: Any]]] {
        if Self.guestMessages {
            return Self.guestMessagesGuestTurns()
        }
        let q4 = Self.daysAgo(1, hour: 18, minute: 40)
        var first: [[String: Any]] = [
            Self.entry("g1u", q4, ["kind": "user", "author": "guest", "author_name": "plotarmordev",
                                   "text": "What changed between the Q4 and Q5 builds?"]),
        ]
        for step in 0..<4 {
            first.append(Self.entry("g1s\(step)", q4 + 5_000 + UInt64(step) * 15_000, [
                "kind": "step", "tool": "read", "intent": "Reading the Q5 changelog", "status": "ok",
            ]))
        }
        first.append(Self.entry("g1r", q4 + 70_000, [
            "kind": "reply", "final": true,
            "text": "Q5 switches the attention kernel to the fused path and drops the extra KV copy. Decode should be faster; prefill about the same.",
        ]))
        first.append(Self.entry("g1e", q4 + 71_000, ["kind": "turn_end", "status": "done"]))

        let bench = Self.today(10, 2)
        var second: [[String: Any]] = [
            Self.entry("g2u", bench, ["kind": "user", "author": "guest", "author_name": "plotarmordev",
                                      "text": "Can you rerun the TensorFold bench against our Q5 build and send me the table?"]),
            Self.entry("g2t", bench + 3_000, ["kind": "thinking",
                                              "text": "Q5 needs the warm-up pass first, or decode looks slower than it is."]),
        ]
        for step in 0..<14 {
            second.append(Self.entry("g2s\(step)", bench + 6_000 + UInt64(step) * 25_000, [
                "kind": "step", "tool": "bash", "intent": "Running the TensorFold bench", "status": "ok",
            ]))
        }
        second.append(Self.entry("g2r", bench + 362_000, [
            "kind": "reply", "final": false,
            "text": "Here are the Q5 numbers against the last baseline:\n\n| Metric | Q5 | Change |\n|---|---|---|\n| Decode | 41.2 tok/s | +36% |\n| Prefill | 1,180 tok/s | +4% |\n\nFull results are in `results/tensorfold-q5.md`.",
        ]))
        second.append(Self.entry(askID, bench + 363_000, askEntry()))
        if answered != nil || formAnswers != nil {
            second.append(Self.entry("g2post", bench + 370_000, [
                "kind": "step", "tool": "bash", "intent": "Posting to the bench sheet", "status": "running",
            ]))
        }
        var result = [first]
        if Self.images {
            result.append(Self.imagesTurn(at: Self.today(9, 45), author: "guest", authorName: "plotarmordev"))
        }
        result.append(second)
        return result
    }

    // MARK: Helpers

    private static func entry(_ id: String, _ ms: UInt64, _ fields: [String: Any]) -> [String: Any] {
        var entry = fields
        entry["id"] = id
        entry["ts_ms"] = ms
        return entry
    }

    private static func today(_ hour: Int, _ minute: Int) -> UInt64 {
        let now = MockClock.pinned ?? Date()
        return ms(Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: now) ?? now)
    }

    /// The filler turns before the mockup's: question `n` (1 through `fillerCount`, oldest
    /// first) is asked at `fillerAt(n)`, a day apart, the newest two days ago.
    static let fillerCount = 40
    static func fillerAt(_ n: Int) -> UInt64 { daysAgo(fillerCount - n + 2, hour: 11, minute: 15) }

    private static func daysAgo(_ days: Int, hour: Int, minute: Int) -> UInt64 {
        let now = MockClock.pinned ?? Date()
        let day = Calendar.current.date(byAdding: .day, value: -days, to: now) ?? now
        return ms(Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day)
    }

    private static func ms(_ date: Date) -> UInt64 { UInt64(max(date.timeIntervalSince1970, 0) * 1000) }

    static func encode(id: String, result: [String: Any]) -> String {
        let object: [String: Any] = ["id": id, "result": result]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    static func error(id: String, code: String, message: String) -> String {
        encode(id: id, result: [:]).replacingOccurrences(
            of: #""result":{}"#, with: #""error":{"code":"\#(code)","message":"\#(message)"}"#)
    }

    static func requestObject(_ line: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
    }
}

/// The owner side of the `chatview` mock: the Agents home with an omp agent (`herdr-app`)
/// waiting on a question, on a server that advertises `agent_transcript` and `agent_answer`.
/// Everything else falls through to `MockTransport`.
struct ChatMockTransport: HerdrTransport {
    static let paneID = "w9:p1"
    private let base = MockTransport()

    /// `HERDR_MOCK_CHAT_STARTUP=code,code,…`: herdr-app's first `agent.transcript` calls answer
    /// these error codes in order, then the conversation. A just-started omp agent answers
    /// `transcript_unsupported` until omp's integration reports a session (#604).
    private static var startupErrors: ScriptedCodes {
        UITestConfig.cached {
            ScriptedCodes(UITestConfig.environment["HERDR_MOCK_CHAT_STARTUP"]?
                .split(separator: ",").map(String.init) ?? [])
        }
    }

    /// `HERDR_MOCK_CHAT_OLDER_DELAY=<seconds>`: older pages (`before`) answer that much later,
    /// so a test can act while one is still on the way.
    private static var olderDelay: Double {
        UITestConfig.environment["HERDR_MOCK_CHAT_OLDER_DELAY"].flatMap(Double.init) ?? 0
    }

    /// `HERDR_MOCK_CHAT_REFUSE_AFTER=<n>`: herdr-app's `agent.transcript` answers the
    /// conversation n times, then `transcript_unsupported` from then on, as an agent whose
    /// session went away: the app keeps the conversation it has, Chat is refused (recoverable),
    /// and the prompt history shows its cached rows read-only.
    private static var refusal: RefuseAfter {
        UITestConfig.cached { RefuseAfter(UITestConfig.environment["HERDR_MOCK_CHAT_REFUSE_AFTER"].flatMap(Int.init)) }
    }

    private final class RefuseAfter: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int?
        init(_ answers: Int?) { remaining = answers }
        /// Whether this call is refused; counts it as answered otherwise.
        func refuses() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let left = remaining else { return false }
            if left <= 0 { return true }
            remaining = left - 1
            return false
        }
    }

    private final class ScriptedCodes: @unchecked Sendable {
        private let lock = NSLock()
        private var codes: [String]
        init(_ codes: [String]) { self.codes = codes }
        func next() -> String? {
            lock.lock(); defer { lock.unlock() }
            return codes.isEmpty ? nil : codes.removeFirst()
        }
    }

    /// `HERDR_MOCK_CHAT_SLEEPING=1` (or `unsupported`): `herdr-app` starts hibernated
    /// (`hibernated: true`, `agent_status: "idle"`). `pane.wake` and `agent.prompt` wake it.
    /// `unsupported` also refuses `agent.transcript` with `transcript_unsupported` while asleep.
    private static var sleepingMode: String? { UITestConfig.environment["HERDR_MOCK_CHAT_SLEEPING"] }
    private static var sleepingState: SleepingState {
        UITestConfig.cached {
            SleepingState(
                initiallySleeping: sleepingMode == "1" || sleepingMode == "unsupported",
                refusesTranscriptWhileSleeping: sleepingMode == "unsupported"
            )
        }
    }

    private final class SleepingState: @unchecked Sendable {
        private let lock = NSLock()
        private var hibernated: Bool
        let refusesTranscriptWhileSleeping: Bool
        let sinceUnixMs: UInt64

        init(initiallySleeping: Bool, refusesTranscriptWhileSleeping: Bool) {
            self.hibernated = initiallySleeping
            self.refusesTranscriptWhileSleeping = refusesTranscriptWhileSleeping
            let twoHoursAgo = Date().addingTimeInterval(-7200)
            self.sinceUnixMs = UInt64(max(0, twoHoursAgo.timeIntervalSince1970 * 1000))
        }

        var isHibernated: Bool { lock.withLock { hibernated } }

        func wake() {
            lock.withLock { hibernated = false }
        }
    }

    func roundTrip(_ requestLine: String) async throws -> String {
        if let response = await ChatUXSmoke.reply(requestLine) { return response }
        let request = ChatMockConversation.requestObject(requestLine)
        let id = request["id"] as? String ?? "mock"
        let params = request["params"] as? [String: Any] ?? [:]
        switch request["method"] as? String {
        case "ping":
            // A host that keeps turn origins whenever the conversation carries them.
            let turnOrigin = ChatMockConversation.origins == nil ? "" : #","turn_origin":true"#
            let hibernation = Self.sleepingMode == nil ? "" : #","pane_hibernation":true"#
            let transcriptClaude = UITestConfig.environment["HERDR_MOCK_TRANSCRIPT_CLAUDE"] == "1" ? #","transcript_claude":true"# : ""
            let siteProxy = ChatMockLiveBrowser.enabled ? #","site_proxy":true"# : ""
            return #"{"id":"\#(id)","result":{"type":"pong","version":"0.9.4","protocol":22,"capabilities":{"agent_transcript":true,"agent_answer":true,"agent_avatar":true,"agent_transcript_review":true\#(turnOrigin)\#(ChatMockAskForm.capability)\#(TopicsMock.capability)\#(ChatMockPromptLog.capability)\#(ChatMockConversation.imagesCapability)\#(ChatMockConversation.gitmootCapability)\#(ChatMockConversation.compactingCapability)\#(ChatMockConversation.inlinePagesCapability)\#(hibernation)\#(transcriptClaude)\#(siteProxy)\#(ChatMockCommands.capability)\#(ChatMockSignIn.capability)}}}"#
        case "site.list" where ChatMockLiveBrowser.enabled:
            return ChatMockLiveBrowser.shared.siteList(id: id)
        case "site.open_port" where ChatMockLiveBrowser.enabled:
            return ChatMockLiveBrowser.shared.siteOpenPort(id: id, params: params)
        case "prompt_log.list" where ChatMockPromptLog.enabled:
            return ChatMockPromptLog.shared.list(id: id)
        case "prompt_log.mark_read" where ChatMockPromptLog.enabled:
            return ChatMockPromptLog.shared.markRead(id: id, params: params)
        case "agent.list":
            return AgentAvatarMockServer.overlay(#"{"id":"\#(id)","result":{"type":"agent_list","agents":[\#(Self.agentsJSON)]}}"#)
        case "agent.get" where params["target"] as? String == Self.paneID || params["target"] as? String == "herdr-app":
            return #"{"id":"\#(id)","result":{"type":"agent_info","agent":\#(Self.herdrAppJSON)}}"#
        case "agent.transcript":
            let target = params["target"] as? String
            // `HERDR_MOCK_TOPICS`: herdr-app's topics, each its own conversation.
            if let topic = params["topic"] as? String, target == Self.paneID || target == "herdr-app" {
                return TopicsMock.owner.transcript(id: id, topic: topic,
                                                   relayEntries: params["relay_entries"] as? Bool == true)
            }
            // Under `HERDR_MOCK_CHAT_GROWTH` or `HERDR_CHAT_UX_TOOLS`, llm-opt (w9:p3) also
            // serves the conversation so tests can switch between two Chat-capable agents.
            let toolsMode = UITestConfig.environment["HERDR_CHAT_UX_TOOLS"] == "1"
            let claudeMode = UITestConfig.environment["HERDR_MOCK_TRANSCRIPT_CLAUDE"] == "1"
            let served = target == Self.paneID || target == "herdr-app"
                || ((ChatMockConversation.grows || toolsMode) && (target == "w9:p3" || target == "llm-opt"))
                || (claudeMode && (target == "w9:p2" || target == "keephair"))
            guard served else {
                return ChatMockConversation.error(id: id, code: "transcript_unsupported", message: "not an omp agent")
            }
            if let code = Self.startupErrors.next() {
                return ChatMockConversation.error(id: id, code: code, message: "agent still starting")
            }
            if Self.sleepingState.isHibernated && Self.sleepingState.refusesTranscriptWhileSleeping
                && (target == Self.paneID || target == "herdr-app") {
                return ChatMockConversation.error(id: id, code: "transcript_unsupported", message: "pane is hibernated")
            }
            if Self.refusal.refuses() {
                return ChatMockConversation.error(id: id, code: "transcript_unsupported", message: "session closed")
            }
            if Self.olderDelay > 0, params["before"] is String {
                try? await Task.sleep(for: .seconds(Self.olderDelay))
            }
            return ChatMockConversation.owner.transcript(id: id, params: params)
        case "agent.transcript.image":
            return ChatMockReplyImages.handle(id: id, params: params)
        case "fs.stat_file" where ChatMockConversation.inlinePages:
            return ChatMockInlinePages.statFile(id: id, params: params)
        case "fs.read_range" where ChatMockConversation.inlinePages:
            return ChatMockInlinePages.readRange(id: id, params: params)
        case "gitmoot.message.show":
            return ChatMockGitmootMessages.handle(id: id, params: params)
        case "gram.get_file" where ChatMockAttachments.handles(params["id"] as? String):
            if ChatMockAttachments.connectionIsDown { throw TransportError.closedBeforeResponse }
            return ChatMockAttachments.getFile(id: id, params: params)
        case "gram.get_file_chunk" where ChatMockAttachments.handles(params["id"] as? String):
            if ChatMockAttachments.connectionIsDown { throw TransportError.closedBeforeResponse }
            return ChatMockAttachments.getFileChunk(id: id, params: params)
        case "agent.commands.list" where ChatMockCommands.enabled:
            return ChatMockCommands.shared.list(id: id)
        case "agent.commands.run" where ChatMockCommands.enabled:
            return ChatMockCommands.shared.run(id: id, params: params)
        case let method? where method.hasPrefix("agent.signin."):
            return ChatMockSignIn.shared.handle(method, id: id, params: params)
        case "agent.answer":
            return ChatMockConversation.owner.answer(id: id, params: params)
        case "agent.answer_form":
            return ChatMockConversation.owner.answerForm(id: id, params: params)
        case "agent.dismiss_ask":
            return ChatMockConversation.owner.dismissAsk(id: id, params: params)
        case "agent.prompt":
            if ChatMockSignIn.shared.refusesPrompts {
                return ChatMockConversation.error(id: id, code: "agent_blocked", message: "omp is not signed in")
            }
            if Self.sleepingState.isHibernated { Self.sleepingState.wake() }
            return ChatMockConversation.owner.prompt(id: id, params: params)
        case "pane.wake":
            Self.sleepingState.wake()
            return #"{"id":"\#(id)","result":{"type":"ok"}}"#
        default:
            if let method = request["method"] as? String,
               let reply = await TopicsMock.owner.reply(method: method, id: id, params: params) {
                return reply
            }
            return try await base.roundTrip(requestLine)
        }
    }

    func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
        // `HERDR_MOCK_TOPICS_SWITCH_APPLY_AFTER`: the all-panes status stream herdr-app's held
        // Topics switch is applied on (see `TopicsMock.agentStatusStream`).
        if requestLine.contains(#""id":"herdrkit:events.subscribe:agent-status""#),
           let stream = TopicsMock.owner.agentStatusStream(paneID: Self.paneID) {
            return stream
        }
        if ChatMockPromptLog.enabled, requestLine.contains("prompt_log.changed") {
            return ChatMockPromptLog.shared.changes()
        }
        // `HERDR_MOCK_TOPICS_START_FAILS`: herdr-app's `agent.topics.changed` (start_failed).
        if TopicsMock.enabled, TopicsMock.startFailsAfter != nil,
           requestLine.contains("herdrkit:events.subscribe:agent-topics") {
            return TopicsMock.owner.topicEvents()
        }
        if ChatMockLiveBrowser.enabled, requestLine.contains(#""method":"site.http.stream""#) {
            let req = ChatMockConversation.requestObject(requestLine)
            let id = req["id"] as? String ?? "mock"
            let params = req["params"] as? [String: Any] ?? [:]
            return ChatMockLiveBrowser.shared.siteHTTPStream(id: id, params: params)
        }
        if ChatMockLiveBrowser.enabled, requestLine.contains("site.list_changed") {
            return AsyncThrowingStream { $0.finish() }
        }
        return base.stream(requestLine)
    }

    /// `HERDR_MOCK_STILL=1`: no agent reads working. A working row's spinner animates
    /// forever, which keeps XCUITest from ever seeing the app idle.
    private static var still: Bool { UITestConfig.environment["HERDR_MOCK_STILL"] == "1" }

    /// herdr-app (omp, waiting on the question; working once answered), a Claude agent and a
    /// second omp agent, as in the iPad mockup's sidebar.
    private static var agentsJSON: String {
        let working = still ? "idle" : "working"
        return [
            herdrAppJSON,
            #"{"pane_id":"w9:p2","terminal_id":"t-keephair","name":"keephair","avatar":{"style":"mascot","mascot":"cub","sha256":null,"updated_unix_ms":1723041000000},"agent":"claude","agent_status":"\#(working)","cwd":"/root/keephair-repo","terminal_title_stripped":"Running the iPad tests"}"#,
            #"{"pane_id":"w9:p3","name":"llm-opt","agent":"omp","agent_status":"done","cwd":"/root/llm-opt","terminal_title_stripped":"Bench results posted"}"#,
        ].joined(separator: ",")
    }

    /// herdr-app's row, for `agent.list` and `agent.get`.
    private static var herdrAppJSON: String {
        let working = still ? "idle" : "working"
        if Self.sleepingState.isHibernated {
            return #"{"pane_id":"\#(paneID)","name":"herdr-app","agent":"omp","agent_status":"idle","hibernated":true,"hibernated_since_unix_ms":\#(Self.sleepingState.sinceUnixMs),"cwd":"/root/herdr","terminal_title_stripped":"Merge #305 and update the servers?"\#(TopicsMock.owner.topicsEnabledJSON)\#(TopicsMock.owner.topicSessionsJSON)}"#
        }
        // `HERDR_MOCK_TOPICS_SWITCH_BUSY` / `_IDLE`: herdr-app's status for the switch's wait-or-now
        // choice (idle once a held switch was applied).
        let status = ChatMockCommands.agentStatus ?? TopicsMock.owner.switchAgentStatus
            ?? (ChatMockConversation.owner.isAnswered || ChatMockSignIn.enabled ? working : "blocked")
        return #"{"pane_id":"\#(paneID)","name":"herdr-app","agent":"omp","agent_status":"\#(status)","cwd":"/root/herdr","terminal_title_stripped":"Merge #305 and update the servers?"\#(TopicsMock.owner.topicsEnabledJSON)\#(TopicsMock.owner.topicSessionsJSON)\#(ChatMockSignIn.shared.setupJSON)}"#
    }
}

/// Mock `fs.stat_file` / `fs.read_range` responder for invented interactive pages in
/// `HERDR_MOCK_CHAT_INLINE_PAGES=1` UI tests.
enum ChatMockInlinePages {
    private static let pages: [String: (name: String, html: String)] = [
        // No margin set anywhere: the body's own and those of its first and last child count.
        "site/hours.html": (
            name: "hours.html",
            html: """
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Opening hours</title></head>
            <body style="font-family:-apple-system,sans-serif;background:#13162A;color:#F5F5FA;">
            <h2>Opening hours</h2>
            <p>Monday to Friday 9 to 18</p>
            <p>Saturday 10 to 16</p>
            <p>Sunday closed</p>
            <p>Parcels until 17</p>
            <p>Returns until 16</p>
            <p>Holidays closed</p>
            <p>Last line of the page</p>
            </body></html>
            """
        ),
        "site/shop.html": (
            name: "shop.html",
            html: """
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Shop preview</title></head>
            <body style="font-family:-apple-system,sans-serif;padding:20px;margin:0;background:#13162A;color:#F5F5FA;">
            <h2 style="margin-top:0;">Shop preview</h2>
            <p id="count">Not added yet</p>
            <button id="add" style="font:inherit;padding:12px 20px;border-radius:999px;border:0;background:#7B61FF;color:#FFF;">Add gift box</button>
            <script>let n = 0; document.getElementById("add").onclick = () => {
              document.getElementById("count").textContent = "Added " + (++n);
            };</script>
            </body></html>
            """
        ),
        "site/planner.html": (
            name: "planner.html",
            html: """
            <!doctype html>
            <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Order planner</title></head>
            <body style="font-family:-apple-system,sans-serif;padding:20px;margin:0;background:#13162A;color:#F5F5FA;">
            <h2 style="margin-top:0;">Order planner</h2>
            <p id="status">0 tasks checked</p>
            <button id="check" style="font:inherit;padding:12px 20px;border-radius:999px;border:0;background:#7B61FF;color:#FFF;">Check task</button>
            <script>let n = 0; document.getElementById("check").onclick = () => {
              document.getElementById("status").textContent = (++n) + " tasks checked";
            };</script>
            </body></html>
            """
        ),
    ]

    static func statFile(id: String, params: [String: Any]) -> String {
        let path = params["path"] as? String ?? ""
        guard let page = pages[path] else {
            return ChatMockConversation.error(id: id, code: "not_found", message: "page not found")
        }
        let data = Data(page.html.utf8)
        return ChatMockConversation.encode(id: id, result: [
            "type": "file_stat",
            "path": path,
            "name": page.name,
            "mime": "text/html",
            "size": data.count,
            "modified_unix_ms": 1_767_260_000_000,
            "version": "mock-v1-\(page.name)",
        ])
    }

    static func readRange(id: String, params: [String: Any]) -> String {
        let path = params["path"] as? String ?? ""
        guard let page = pages[path] else {
            return ChatMockConversation.error(id: id, code: "not_found", message: "page not found")
        }
        let data = Data(page.html.utf8)
        let offset = min((params["offset"] as? NSNumber)?.intValue ?? 0, data.count)
        let length = max(0, (params["length"] as? NSNumber)?.intValue ?? data.count)
        let end = min(data.count, offset + length)
        let slice = data.subdata(in: offset..<end)
        return ChatMockConversation.encode(id: id, result: [
            "type": "file_range",
            "offset": offset,
            "bytes_base64": slice.base64EncodedString(),
            "eof": end >= data.count,
            "size": data.count,
            "version": "mock-v1-\(page.name)",
        ])
    }
}

/// The web for the mocks' pictures: every address answers with the mock chart, and a UI test
/// hears which file was asked for and can hold the answer (`TerminalInteractionDriver.gate`).
final class MockWebImageURLProtocol: URLProtocol {
    private var answer: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "image/png"])
        else { return }
        if let token = UITestReset.token {
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(UITestNotification.webImageAsked(url.lastPathComponent, token: token) as CFString),
                nil, nil, true)
        }
        answer = Task {
            await TerminalInteractionDriver.gate.pass()
            guard !Task.isCancelled else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: ChatMockReplyImages.png)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() { answer?.cancel() }
}

/// Mock `agent.transcript.image` responder shared by `ChatMockTransport` (owner) and
/// `GuestMockTransport` (guest) when `HERDR_MOCK_CHAT_IMAGES=1`.
enum ChatMockReplyImages {
    /// 320x160 dark benchmark chart PNG (728 bytes).
    private static let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAUAAAACgCAIAAADywSLLAAACn0lEQVR42u3dMU4CQRiAUTEeAEJCOAMnMEQbKgorE2O0pfACdNR2XIDCVmJIrCiobDTGo9DBESylWzO7zM6w7/X+DLP5srPRrK1ub3AG5OncFoCAAQEDAgYBAwIGBAwIGAQMCBgQMAgYEDAgYEDAIGBAwICAAQGDgAEBAwIGAQMCBgQMCBgEDAgYEDAgYBAwIGBAwCBgQMDAcV2U+eF2p28Hobz9bltDwMGfCjhCg4CBZj4DQ1JuXu6qHbierBL/yq1ub+DCI91MM3aEBs/AcKK33wjzBQzuwICAAQEDxfweOHUN/N0mApZuwVgZO0IDAibi7TfafAQMCBgEDAgYEDAgYBAwIGBAwCBgQMCAgAEBg4ABAQMChqbzSp0/4+ePagduZiO7ioDzS/dwrIxxhAYEHPH2G20+jtCB2p2+Hcx3o1y+dPZqv9vWEHDwpzZNmhvl8p3AXjlCg2dgILtnYBrr6eG72oGL5dCuCpj80j0cK2NHaBAwRLz9RpsvYEDAgIBBwICAAQEDAgYBAwIGBAwIGAQMCBgQMAgYEDAgYEDAcNrqeamddxpClgF7pyE4QgPRA/ZOQ3AHBgQMAgYEDAgYBAzkotQfcrQ7/dS+T4JLsiqrKrTfbWsIOPhTE9wIq7Kq7FblCA2egQEBAwIGAQMCBgQMCBgEDAgYEDAIGBAwIGBAwCBgQMCAgAEBg4ABAQMCBgEDAgYEDAgYBAwIGMg54MVymOD8zWx01FWFzV9PVkddVdj8NK9gmnvlDgwUaHV7g+AfDv6nqffj92q/xtvmtvyQy+lrtav6mT+WH3I1v652VV/Tz/JD0ryCae7VfwT/+9JSAQOO0ICAQcCAgAEBAwIGAQMCBgQMCBgEDAgYEDAIGBAwIGBAwCBgIB2/qMp/0WExPM0AAAAASUVORK5CYII="
    static let png = Data(base64Encoded: pngBase64) ?? Data()
    private static let pngSHA256 = "d9017e2f421c0a5a3331ffc8da8d2ddfb2c3f7acbdcef5defe80f68fb25af24e"
    private static let pngSize = 728

    /// 320x120 dark flow diagram GIF87a (1115 bytes).
    private static let gifBase64 = "R0lGODdhQAF4AIIAABMWKh0gOC4zWHpv8F+zfwAAAAAAAAAAACwAAAAAQAF4AEAI/wABCBxIsKDBgwgTKlzIsKHDhxAjSpxIsaLFixgzatzIsaPHjyBDihxJsqTJkyhTqlzJsqXLlzBjypxJs6bNmzg5DhgQoKfPn0CDCh1KtKhRnzs3ChBwtKnTp0+XbiRAAKrVq1epvtyJtatXokk1Lv1KtqxUjVTLqu2q1SXXtXCfhs04Nq5do2czpr3LV2jblm/7Cu45F2PdwYLzYtyLuO9floEb3y188bBku4ovMr4c9/HKyJzXUrZoObTazBY3my7rOafr17Bjy55Nu7bt27hz697Nu7fv38CDCx9OvLjx48iTK1/OvLnz5wx3Sp9Ovbr169iza7+udKn37+DDi/8fT768efFTqapfz769+/fw48t3v5XnatEDut9fi7qi6v1sEVAfgGWNVlFpBF7VH0X/JQhVaymB5iBU21VIHVMTYiXAfByylyFWEKIk4YdHGUgRgiTiJUB6KT4ooFv2tdiUiROhKKNQC07U4I1BhXiShUAGKaR23Z1n5JFIJrkiWh026eST8UEn5ZRUVmnllVhmqeWWXHbp5ZdghinmmGSWaeaZaKap5ppstunmm3DGKeecdNZpJ0Ij8ggUjRLZqKdPOUq04589+WhSnoQGwGdEfhIaaESDEmpoSYgSuihEjf75KESR/jkpSZX+eelDmeq56UOd6vnpSKHqOapDpfL/eKpDqfK4qkit8vhqQ7HeOGtDtd54a0i53rgrQ73K+CtDwco4LEjFynjsQsm2uOxCzbb47EfRtjitQtWmeK1C2aa4rUfdpvhtQuGSOG5C5ZJ4bkfpkrguQu1++C5C8X44r04xJrpnfmJhKDBQ+x7Ub4b/3unwwxBHLPHEFFds8cUYZ6zxxhx37PHHIIcs8sgkl2zyySinrPLKLLfs8sswxyzzzDTXbPPNOOes88489+zzz0AHLfTQ0A5p9NFAFqnk0kwnmR6UUEfd4YAHD6xf1T8lbNDCEzasUb0f3ntQvhlqXRDXDnqdEdgZim0Q2ROaTRDaCaqNEdsTul0Q3A7K/z0Q3QTafRHeDupNEN8J+i0Q4AAKbhHhCRo+EOIEKg4A4/s5XhHkBEouEOUAWo75fZpTxDmAngMA+n6iV4W1T6VPdPp+qa9+X+uvw/4iYAFjXbvBr+OeewCxSzT7fb8PH4DwuRcf0fGrIY0d8FhvKPV7yjsPEfSmJT88869r/xD3oXmfO/hYi+8Q+ZyZH/ySerne/O6Q9V61+9XDv5j84dP/mf0Hw1/V0Fc19TWEfZcR4MEIeDADRgeAAlOgwBgoMAcuBIGSkWCiKJgoCyoEg43RoKP0pxn+pc9/KgEhYkSoKRKmxoQFRGGEpEfDGkpHaU3LoQ7D87Tr+fCHMiSaECiHSMQiGvGISEyiEpfIxCY68YlQjKIUp0jFKlrxiljMoha3yMUuFiQgADs="
    private static let gifSHA256 = "75eaa0cc9e548cb8ab56bedc07fb81c2e91cbe455dd517d7688d7f9ad92e9c36"
    private static let gifSize = 1115

    static func handle(id: String, params: [String: Any]) -> String {
        guard ChatMockConversation.imagesMode == "1" else {
            return ChatMockConversation.error(id: id, code: "transcript_images_unsupported",
                                              message: "inline reply images are not enabled")
        }
        guard let rawPath = params["path"] as? String,
              let path = ChatReplyImage.normalizeLocalImagePath(rawPath)
        else {
            return ChatMockConversation.error(id: id, code: "image_not_referenced",
                                              message: "image path is not referenced")
        }
        let wantsThumbnail = params["thumbnail"] != nil
        switch path {
        case "/tmp/mock-chart.png":
            if wantsThumbnail {
                return ChatMockConversation.encode(id: id, result: [
                    "type": "transcript_image_thumbnail",
                    "name": "mock-chart.png",
                    "mime": "image/png",
                    "size": pngSize,
                    "sha256": pngSHA256,
                    "width": 320,
                    "height": 160,
                    "thumbnail_size": pngSize,
                    "data_base64": pngBase64,
                ])
            }
            return ChatMockConversation.encode(id: id, result: [
                "type": "transcript_image_chunk",
                "name": "mock-chart.png",
                "mime": "image/png",
                "size": pngSize,
                "sha256": pngSHA256,
                "offset": 0,
                "data_base64": pngBase64,
            ])
        case "/tmp/mock-diagram.gif":
            if wantsThumbnail {
                return ChatMockConversation.error(id: id, code: "thumbnail_unavailable",
                                                  message: "only JPEG and PNG images have thumbnails")
            }
            return ChatMockConversation.encode(id: id, result: [
                "type": "transcript_image_chunk",
                "name": "mock-diagram.gif",
                "mime": "image/gif",
                "size": gifSize,
                "sha256": gifSHA256,
                "offset": 0,
                "data_base64": gifBase64,
            ])
        case "/tmp/mock-missing.png":
            return ChatMockConversation.error(id: id, code: "not_found",
                                              message: "referenced image file was not found")
        default:
            return ChatMockConversation.error(id: id, code: "image_not_referenced",
                                              message: "image is not referenced in assistant replies")
        }
    }
}

/// Mock `gram.get_file` / `gram.get_file_chunk` responder for sent 7B attachments
/// (`HERDR_MOCK_CHAT_ATTACHMENTS=1`).
enum ChatMockAttachments {
    private static let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAUAAAACgCAIAAADywSLLAAACn0lEQVR42u3dMU4CQRiAUTEeAEJCOAMnMEQbKgorE2O0pfACdNR2XIDCVmJIrCiobDTGo9DBESylWzO7zM6w7/X+DLP5srPRrK1ub3AG5OncFoCAAQEDAgYBAwIGBAwIGAQMCBgQMAgYEDAgYEDAIGBAwICAAQGDgAEBAwIGAQMCBgQMCBgEDAgYEDAgYBAwIGBAwCBgQMDAcV2U+eF2p28Hobz9bltDwMGfCjhCg4CBZj4DQ1JuXu6qHbierBL/yq1ub+DCI91MM3aEBs/AcKK33wjzBQzuwICAAQEDxfweOHUN/N0mApZuwVgZO0IDAibi7TfafAQMCBgEDAgYEDAgYBAwIGBAwCBgQMCAgAEBg4ABAQMChqbzSp0/4+ePagduZiO7ioDzS/dwrIxxhAYEHPH2G20+jtCB2p2+Hcx3o1y+dPZqv9vWEHDwpzZNmhvl8p3AXjlCg2dgILtnYBrr6eG72oGL5dCuCpj80j0cK2NHaBAwRLz9RpsvYEDAgIBBwICAAQEDAgYBAwIGBAwIGAQMCBgQMAgYEDAgYEDAcNrqeamddxpClgF7pyE4QgPRA/ZOQ3AHBgQMAgYEDAgYBAzkotQfcrQ7/dS+T4JLsiqrKrTfbWsIOPhTE9wIq7Kq7FblCA2egQEBAwIGAQMCBgQMCBgEDAgYEDAIGBAwIGBAwCBgQMCAgAEBg4ABAQMCBgEDAgYEDAgYBAwIGMg54MVymOD8zWx01FWFzV9PVkddVdj8NK9gmnvlDgwUaHV7g+AfDv6nqffj92q/xtvmtvyQy+lrtav6mT+WH3I1v652VV/Tz/JD0ryCae7VfwT/+9JSAQOO0ICAQcCAgAEBAwIGAQMCBgQMCBgEDAgYEDAIGBAwIGBAwCBgIB2/qMp/0WExPM0AAAAASUVORK5CYII=") ?? Data()
    private static let traceData = Data(#"{"frame_ms":48.6,"chunk_mesh_rebuild_ms":29.4,"water_reflection_ms":11.8}"#.utf8)
    private static let notesData = Data("# HUD Notes\n\n- Minimap overlaps Inventory button at 1280x800.\n- Panning triggers full chunk mesh rebuild.\n".utf8)

    private static let files: [String: (name: String, mime: String, data: Data)] = [
        "gram-att-single": ("single-hud-capture.png", "image/png", pngData),
        "gram-att-hud": ("world-hud-overlap.png", "image/png", pngData),
        "gram-att-perf": ("fast-pan-frame-drop.png", "image/png", pngData),
        "gram-att-hud2": ("village-pass.png", "image/png", pngData),
        "gram-att-perf2": ("frame-timing.png", "image/png", pngData),
        "gram-att-water": ("water-shader.png", "image/png", pngData),
        "gram-att-trace": ("frame-trace.json", "application/json", traceData),
        "gram-att-notes": ("hud-notes.md", "text/markdown", notesData),
    ]

    static func handles(_ messageID: String?) -> Bool {
        guard let messageID else { return false }
        return files[messageID] != nil
    }

    /// `HERDR_MOCK_CHAT_ATTACHMENTS_DROP=<seconds>`: file requests die with the connection for
    /// that long from the first one.
    static var connectionIsDown: Bool {
        guard let seconds = UITestConfig.environment["HERDR_MOCK_CHAT_ATTACHMENTS_DROP"].flatMap(Double.init)
        else { return false }
        let backAt: Date = UITestConfig.cached { Date().addingTimeInterval(seconds) }
        return Date() < backAt
    }

    static func getFile(id: String, params: [String: Any]) -> String {
        guard let messageID = params["id"] as? String, let entry = files[messageID] else {
            return ChatMockConversation.error(id: id, code: "not_found", message: "Attachment not found")
        }
        return ChatMockConversation.encode(id: id, result: [
            "type": "gram_file_content",
            "name": entry.name,
            "mime": entry.mime,
            "size": entry.data.count,
            "data_base64": entry.data.base64EncodedString(),
        ])
    }

    static func getFileChunk(id: String, params: [String: Any]) -> String {
        guard let messageID = params["id"] as? String, let entry = files[messageID] else {
            return ChatMockConversation.error(id: id, code: "not_found", message: "Attachment not found")
        }
        let offset = (params["offset"] as? Int) ?? (params["offset"] as? NSNumber)?.intValue ?? 0
        let clampedOffset = min(max(offset, 0), entry.data.count)
        let chunkEnd = min(clampedOffset + HerdrClient.gramMaxChunkBytes, entry.data.count)
        let slice = entry.data.subdata(in: clampedOffset..<chunkEnd)
        return ChatMockConversation.encode(id: id, result: [
            "type": "gram_file_chunk",
            "name": entry.name,
            "mime": entry.mime,
            "size": entry.data.count,
            "offset": clampedOffset,
            "data_base64": slice.base64EncodedString(),
        ])
    }
}

/// Mock `gitmoot.message.show` responder (`HERDR_MOCK_CHAT_GITMOOT=1`).
/// Includes two full markdown messages (`702409`, `702411`) and one error (`702424`) so
/// tests cover both full rendering and per-message error fallback.
enum ChatMockGitmootMessages {
    static func handle(id: String, params: [String: Any]) -> String {
        guard ChatMockConversation.gitmootMode == "1" || ChatMockConversation.chatBoard else {
            return ChatMockConversation.error(
                id: id,
                code: "invalid_request",
                message: "unknown variant `gitmoot.message.show`"
            )
        }
        guard let msgID = params["id"] as? String else {
            return ChatMockConversation.error(id: id, code: "invalid_params", message: "missing id")
        }
        switch msgID {
        case "702409":
            return ChatMockConversation.encode(id: id, result: [
                "type": "gitmoot_message",
                "id": 702409,
                "thread_id": 701636,
                "reply_to": 702393,
                "from": "fleetup",
                "to": "herdr-app",
                "kind": "message",
                "created_at": "2026-12-20T14:33:11Z",
                "message": """
                FLEETUP: Both are rolled to `0.9.5-preview.2026-12-20-791967ab6da0` (`791967ab6da0`) by live handoff, with no restart.

                - **hetzner2**: waited until load stayed under 16 (it was 3.2), then handed off. Server pid 614633 → 1663273.
                - **pi-tv**: server pid 1078 → 145574, panes `w1:p1` and `w1:p3` kept.

                Rollback on each host: the old binary is kept at `/usr/local/bin/herdr.fleetup-prev`.
                """,
            ])
        case "702411":
            return ChatMockConversation.encode(id: id, result: [
                "type": "gitmoot_message",
                "id": 702411,
                "thread_id": 702411,
                "from": "herdrup-ci",
                "to": "herdr-app",
                "kind": "message",
                "created_at": "2026-12-20T14:35:00Z",
                "message": """
                herdrup-ci: profiled `iphone-app` (the critical path, ~31 min) from its xcresult (`j_5d8d0a25`, 256 tests, 49.3 test-min over 2 clones).

                App launches are 41% of it: 261 launches × 4.7 s = 20.2 min. A key-agnostic reset would save roughly -8 min on `iphone-app` wall.
                """,
            ])
        case "702424":
            return ChatMockConversation.error(
                id: id,
                code: "gitmoot_message_not_found",
                message: "message 702424 not found"
            )
        case "901001":
            return ChatMockConversation.encode(id: id, result: [
                "type": "gitmoot_message",
                "id": "901001",
                "thread_id": "901001",
                "from": "isim",
                "to": "herdr-app",
                "message": "ISIM: Can we ship the updated chat board layout once the simulator pictures look clean and every check is green? Make sure both phone and iPad side-by-side widths keep the status panel under half the screen.",
                "created_at": "2026-12-29T09:15:00Z",
                "kind": "message",
            ])
        case "901002":
            return ChatMockConversation.encode(id: id, result: [
                "type": "gitmoot_message",
                "id": "901002",
                "thread_id": "901002",
                "from": "jarvis",
                "to": "herdr-app",
                "message": "The owner would like to see the pictures first.",
                "created_at": "2026-12-29T09:16:00Z",
                "kind": "message",
            ])
        default:
            return ChatMockConversation.error(
                id: id,
                code: "gitmoot_message_not_found",
                message: "message \(msgID) not found"
            )
        }
    }
}

/// Mock `site.*` server for `HERDR_MOCK_LIVE_BROWSER=1` UI tests (Step 4, herdrup#1554).
/// Serves invented shop pages over the real `SiteLoopbackBridge` + `LiveBrowserWebView`,
/// including a `/drop` path that simulates a connection cut and recovers on Try again.
final class ChatMockLiveBrowser: @unchecked Sendable {
    static var enabled: Bool { UITestConfig.environment["HERDR_MOCK_LIVE_BROWSER"] == "1" }
    static var shared: ChatMockLiveBrowser { UITestConfig.cached { ChatMockLiveBrowser() } }

    private let lock = NSLock()
    private var revision: UInt64 = 1
    private var droppedOnce = false

    private var sitePayload: [String: Any] {
        [
            "id": "site_mock_shop",
            "pane_id": ChatMockTransport.paneID,
            "port": 5173,
            "scheme": "http",
            "host_label": "localhost:5173",
            "source": "process_tree",
        ]
    }

    func siteList(id: String) -> String {
        let rev = lock.withLock { () -> UInt64 in
            revision += 1
            return revision
        }
        return ChatMockConversation.encode(id: id, result: [
            "sites": [sitePayload],
            "revision": rev,
        ])
    }

    func siteOpenPort(id: String, params: [String: Any]) -> String {
        let port = params["port"] as? Int ?? 5173
        let rev = lock.withLock { () -> UInt64 in
            revision += 1
            return revision
        }
        return ChatMockConversation.encode(id: id, result: [
            "site": [
                "id": "site_mock_\(port)",
                "pane_id": ChatMockTransport.paneID,
                "port": port,
                "scheme": "http",
                "host_label": "localhost:\(port)",
                "source": "owner_port",
            ],
            "revision": rev,
        ])
    }

    func siteHTTPStream(id: String, params: [String: Any]) -> AsyncThrowingStream<String, Error> {
        let path = (params["path"] as? String) ?? "/"
        let shouldDrop = lock.withLock { () -> Bool in
            if path == "/drop" && !droppedOnce {
                droppedOnce = true
                return true
            }
            return false
        }
        return AsyncThrowingStream { cont in
            if shouldDrop {
                let errLine = #"{"type":"error","error":{"code":"site_not_found","message":"Site stopped"}}"#
                cont.yield(errLine)
                cont.finish()
                return
            }
            let html: String
            switch path {
            case "/orders":
                html = """
                <!doctype html><html lang="en"><head><meta charset="utf-8"><title>Orders</title></head>
                <body style="font-family:-apple-system,sans-serif;padding:24px;">
                <h1>December Orders</h1><p>312 gift box orders.</p>
                <a href="/" id="go-home">Back Home</a>
                </body></html>
                """
            case "/about":
                html = """
                <!doctype html><html lang="en"><head><meta charset="utf-8"><title>About</title></head>
                <body style="font-family:-apple-system,sans-serif;padding:24px;">
                <h1>About Lume &amp; Clay</h1><p>Invented Lisbon ceramic studio.</p>
                </body></html>
                """
            case "/drop":
                html = """
                <!doctype html><html lang="en"><head><meta charset="utf-8"><title>Recovered</title></head>
                <body style="font-family:-apple-system,sans-serif;padding:24px;">
                <h1>Connection Recovered</h1><p>The local site is back online.</p>
                </body></html>
                """
            default:
                html = """
                <!doctype html><html lang="en"><head><meta charset="utf-8"><title>Lume &amp; Clay</title></head>
                <body style="font-family:-apple-system,sans-serif;padding:24px;">
                <h1>Lume &amp; Clay Home</h1><p>Handcrafted ceramics.</p>
                <p><a href="/orders" id="go-orders">View Orders</a></p>
                <p><a href="/drop" id="go-drop">Simulate Drop</a></p>
                </body></html>
                """
            }
            let body = Data(html.utf8)
            let opened = ChatMockConversation.encode(id: id, result: [
                "type": "site_http_stream_opened",
                "status": 200,
                "headers": [["name": "content-type", "value": "text/html; charset=utf-8"]],
            ])
            let chunk = #"{"type":"chunk","data_base64":"\#(body.base64EncodedString())"}"#
            let end = #"{"type":"end","bytes_sent":\#(body.count),"truncated":false}"#
            cont.yield(opened)
            cont.yield(chunk)
            cont.yield(end)
            cont.finish()
        }
    }
}
#endif
